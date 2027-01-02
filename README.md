# infrared-chart

The Helm chart for **Infrared**: an operator/CRD-driven gitops control plane for
agentic change management. One `helm install` on a management cluster brings up
four components; the operator then bootstraps the gitops repo, Argo CD and the
app-of-apps, and from that point Argo CD manages Infrared itself.

| Component | Image | Port | Role |
|---|---|---|---|
| operator | `<image.registry>/infrared-operator` | 8081 (`/healthz`, `/readyz`) | Reconciles `infrared.darkshift.io` resources (Organization, Cluster, GitopsRepo, AgentRole, AgentWorkflow, AgentWorkflowRun, ...) |
| api | `<image.registry>/infrared-api` | 8080 | REST API over those resources |
| ui | `<image.registry>/infrared-ui` | 8080 | Web UI; proxies `/api` and MCP to the services below. Its Service is the primary one, named `infrared` |
| mcp | `<image.registry>/infrared-mcp` | 8080 | MCP server for agents, authenticated to the API with its own token |

Images come from darkshift's private registries, chosen by the control plane's cloud (`cloud`, ADR 0033): Artifact Registry (`us-central1-docker.pkg.dev/darkshift-preprod/infrared`) for `gcp` or empty, ECR (`977456087177.dkr.ecr.us-east-1.amazonaws.com`) for `aws`; `image.registry` overrides it. Every release is in both, tagged `v0.1.0-alpha.<n>` and pinned by the same digest. The chart is published as an OCI artifact: `oci://us-central1-docker.pkg.dev/darkshift-preprod/infrared/charts/infrared`, versioned `0.1.0-alpha.<n>` until 0.1.0 is released; ask your darkshift contact for pull access.

## Install

```bash
helm install infrared oci://ghcr.io/darkshiftio/charts/infrared \
  --version 0.1.0-alpha.103 --namespace infrared --create-namespace \
  --set managementCluster.name=infrared-mgmt

# The one-time setup token
kubectl -n infrared get secret infrared-setup -o jsonpath='{.data.token}' | base64 -d; echo

# The UI
kubectl -n infrared port-forward svc/infrared 8080:80
# open http://localhost:8080
```

Name the release `infrared`: the UI Service is `{{ include "infrared.fullname" . }}`,
which is exactly `infrared` for that release name, and the gitops template's
`infrared` Application uses release name `infrared` so that adoption lines up.

Private images: create a `kubernetes.io/dockerconfigjson` Secret in the
namespace, or let the chart render it from `imageCredentials` ("Secrets from
values"), and pass `--set 'imagePullSecrets[0].name=infrared-pull'`. The first name
is also handed to the operator (`INFRARED_IMAGE_PULL_SECRET`) for the clusters
it bootstraps, and for runner Jobs: the operator copies the Secret into each
org namespace and sets it on every Job, so the runner image pulls with it too.

**Images from ECR.** For images in an ECR registry, such as
`<account>.dkr.ecr.us-east-1.amazonaws.com/infrared-<component>`, on a cluster whose nodes may pull from it
(an EKS node role with ECR read access), point the chart at it and set **no** pull
secret:

```yaml
image:
  registry: <account>.dkr.ecr.us-east-1.amazonaws.com
operator:
  image:
    tag: v0.1.0
    digest: sha256:...
```

A release that moves a default pin in `values.yaml` also runs `hack/sync-image-defaults.sh`,
which copies the defaults to `charts/infrared/files/image-defaults.yaml` (`make verify` fails
until it does). The chart hands the operator only pins that differ from those defaults, so an
install on the chart's own images carries no pin in its gitops repo's `infrared` Application, and
a new chart version upgrades its images by itself.

(`ci/ecr-values.yaml` renders exactly this in `make verify`.) Nodes without the
credential provider need a dockerconfigjson Secret holding an ECR token, which
expires after 12 hours; use the credential provider instead.

**Clusters outside AWS pull from ghcr.** They cannot reach that ECR registry, so
every component, the runner included, comes from `ghcr.io/darkshiftio` pinned by
digest, with one read-only dockerconfigjson Secret for all of them:

```yaml
image:
  registry: ghcr.io/darkshiftio
imagePullSecrets:
  - name: ghcr-pull        # kubernetes.io/dockerconfigjson, in the release namespace
operator:
  image:
    tag: one-install-1a2b3c4
    digest: sha256:...     # from the image workflow's run summary
runner:
  image:
    tag: one-install-1a2b3c4
    digest: sha256:...
# api, ui and mcp the same way
```

(`ci/ghcr-values.yaml` renders exactly this in `make verify`.) The registry and
the digests have to reach the gitops repo's `infrared` values too, or Argo CD
renders the defaults again once it adopts the release. So for any registry other
than the default, the chart hands the registry and every component's pin to the
operator (`INFRARED_IMAGE_REGISTRY`, and `INFRARED_IMAGES` as JSON:
`{"operator": {"tag": "...", "digest": "sha256:..."}, "api": ..., "ui": ...,
"mcp": ..., "runner": ...}`, and `"agent"` when `agent.image` has a tag or a
digest), and the operator hands them to the gitops template, which writes them
into the `infrared` Application. The Application then carries
the same registry, so the operator keeps receiving them after adoption. On the
default registry neither is set, and the chart version's own pins apply.

The pull Secret itself can come from values, so a fresh install needs nothing
made by hand; see "Secrets from values".

Pinned images, as a pull request sets them (`repo:tag@sha256:...`):

```yaml
api:
  image:
    tag: v0.1.0
    digest: sha256:...
```

## Generated Secrets

| Secret (namespace = release) | Key | Value | Override | Skip rendering |
|---|---|---|---|---|
| `infrared-setup` | `token` | 32 random characters | `setup.token` | `setup.existingSecret` |
| `infrared-session` | `key` | 64 random characters | `session.key` | `session.existingSecret` |
| `<fullname>-mcp-token` | `token` | 48 random characters | `mcp.token` | `mcp.existingSecret` |
| `infrared-api-tokens` | `mcp` | hex sha256 of the MCP token | (derived) | `mcp.existingSecret` |
| `<fullname>-mcp-access` | `token` | 48 random characters | `mcp.access.token` | `mcp.access.existingSecret` |
| `infrared-gitea-admin`, only with `gitea.enabled` | `username`, `password`, `email` | `gitea.gitea.admin.username` and `.email`, and 32 random characters | (none) | `giteaAdmin.existingSecret` |

The names `infrared-setup`, `infrared-session` and `infrared-api-tokens` are
fixed: the API reads them by name from the release namespace. On `helm install`
and `helm upgrade` each value is generated once and then kept (via `lookup`);
tokens the API adds to `infrared-api-tokens`, and the `owner.<name>` key it writes
beside each with the admin the token was minted for, are preserved across upgrades. Every
generated Secret carries `helm.sh/resource-policy: keep`, so neither uninstalling
nor switching to `existingSecret` deletes a live credential.

infrared-mcp gets its two tokens both ways. `<fullname>-mcp-token` and
`<fullname>-mcp-access`, or the `existingSecret` each names, are mounted
read-only at `/var/run/infrared/api-token/token` (`INFRARED_API_TOKEN_FILE`) and
`/var/run/infrared/mcp-access/token` (`INFRARED_MCP_TOKEN_FILE`), and infrared-mcp
`640546c` and later reads each file again at every use, in place of its variable.
A new value counts within the kubelet's sync period, about a minute, with no
restart: a rotation, and a restore, which writes the saved tokens back after
`helm install` has started the pod. The same Secrets also set
`INFRARED_API_TOKEN` and `INFRARED_MCP_TOKEN`, as before, for an image from
before the files, mid-roll, pinned by an older Application or after a rollback:
it reads those, keeps the tokens it started with until it restarts, and still
asks for a token on `/mcp`.

**Argo CD adoption.** Argo CD renders charts with `helm template`, where `lookup`
returns nothing, so a chart that relied on `lookup` would regenerate every Secret
on every sync. Once Argo CD adopts the release, the gitops values must carry:

```yaml
setup:   { existingSecret: infrared-setup }
session: { existingSecret: infrared-session }
mcp:     { existingSecret: infrared-mcp-token, access: { existingSecret: infrared-mcp-access } }
giteaAdmin: { existingSecret: infrared-gitea-admin }   # with gitea.enabled
```

The gitops template's `infrared` Application (sync wave 40) already sets these
(`mcp.access` from template v0.1.7). An install adopted before 0.1.0-alpha.6 has
no `infrared-mcp-access` Secret yet: create it once (key `token`, 48 random
characters) before the pull request that moves to alpha.6 and adds the value.
With them set, the chart renders no Secret at all and the ones from the first
`helm install` stay in place.

## Secrets from values

Three Secrets that a person used to make by hand before `helm install` can come from
values. Each is rendered only when its value is set, so by default the chart
renders neither. Pass the values with `--set-file`, so they are never written into
a values file; the chart trims surrounding whitespace, such as a file's final
newline.

| Secret (namespace = release) | Type, key | From | Read by |
|---|---|---|---|
| The name in `imagePullSecrets[0]` | `kubernetes.io/dockerconfigjson`, `.dockerconfigjson`: one entry for `imageCredentials.registry` (default `ghcr.io`) | `imageCredentials.username` and `imageCredentials.password`, both or neither. Neither: the Secret must already exist, as before | The kubelet for every pod; the operator for Argo CD's chart repository Secret and for runner Jobs, which it copies the Secret to |
| `infrared-platform-tokens` | `Opaque`: `cloudflare-api-token`, `cloudflare-domain-api-token`, `cloudflare-tunnel-credentials`, `backup-access-key-id` and `backup-secret-access-key`, `google-client-id` and `google-client-secret`, `alerts-slack-webhook`, a key for each token set; with `codeIndex.enabled`, also the code index's five keys (see "The code index") | `platformTokens.cloudflareApiToken`; `platformTokens.cloudflareDomainApiToken` and `platformTokens.cloudflareTunnelCredentials` (see "The Installation's edge and previews"); `platformTokens.backupAccessKeyId` and `platformTokens.backupSecretAccessKey`, both or neither; `platformTokens.googleClientId` and `platformTokens.googleClientSecret`, both or neither; `platformTokens.alertsSlackWebhook`; the code index's record (`codeIndex.knowledge`) and GitHub App (`platformTokens.codeIndexGithubAppId`, `.codeIndexGithubAppInstallationId` and `.codeIndexGithubAppPrivateKey`, all three or none); `platformTokens.existingSecret: infrared-platform-tokens` when it already exists | The gitops template's External Secrets component: the ClusterSecretStore `infrared-platform` reads this Secret, and an ExternalSecret copies each token to the namespace that uses it. The API reads the Google client itself |
| `infrared-license` | `Opaque`, `license`: the install's licence, one line starting `irl1.` | `license.key` (`--set-file license.key=<file>`); refused with `license.existingSecret`, which names a Secret of your own with key `license` instead and renders none | The API (`GET`/`PUT /v1/license`, Settings) and the operator, which pause new agent steps and promotions to production zones without a valid licence once the 0.1 open beta ends on November 30, 2026; both read `license.existingSecret`'s Secret when it is set (`INFRARED_LICENSE_SECRET`) |

```bash
helm install infrared oci://ghcr.io/darkshiftio/charts/infrared --version <version> \
  -n infrared --create-namespace -f values.yaml \
  --set-file imageCredentials.password="$HOME/path/to/registry-token" \
  --set-file platformTokens.cloudflareApiToken="$HOME/path/to/cloudflare-token" \
  --set-file platformTokens.backupAccessKeyId="$HOME/path/to/backup-key-id" \
  --set-file platformTokens.backupSecretAccessKey="$HOME/path/to/backup-key-secret"
```

with `imagePullSecrets: [{name: ghcr-pull}]` and `imageCredentials.username` in
`values.yaml`. Write `$HOME`, not `~`: the shell does not expand a `~` after
`=` in these arguments. A token kept elsewhere, such as in SSM, goes in on a
pipe, so it is never in a file: `--set-file key=<(command that prints it)`.
Both Secrets carry `helm.sh/resource-policy: keep`. After Argo CD adopts the
release it renders the chart without these values, so it renders neither
Secret, and the ones from the install stay in place.

Pass the backup bucket's key at install only. Once Infrared runs, a platform
admin may set a new key in Settings, Backups, which Infrared writes into the
same two keys of `infrared-platform-tokens`; a later plain `helm upgrade` that
passes `platformTokens.backupAccessKeyId` and `.backupSecretAccessKey` again
overwrites that key with the one from the files.

## The registry token

```yaml
registryToken:
  gcpServiceAccount: registry-reader@darkshift-preprod.iam.gserviceaccount.com
```

For a private Artifact Registry in Google Cloud, on GKE with Workload Identity
(no key: the organization forbids them). GKE's nodes pull every pod's image as
their own service account, so the pods need no pull secret; but two things
pull by themselves: Argo CD's repo-server, which fetches this chart from
`gitops.chartRepository` once it adopts the release, and the gitops template's
copy of Substrate's images into the registry inside the cluster. With a Google
service account set, the chart renders:

| Object (namespace = release) | What |
|---|---|
| ServiceAccount `registry-token` | annotated `iam.gke.io/gcp-service-account: <gcpServiceAccount>` |
| Role and RoleBinding `registry-token` | create Secrets (RBAC cannot limit a create to a name); get, update and patch the Secret `registry-token` alone |
| Job `registry-token-first` | a `post-install,post-upgrade` hook (under Argo CD, a PostSync hook): the first token, before the operator bootstraps Argo CD |
| CronJob `registry-token` | every 30 minutes, since a token lasts an hour |

Each run checks that the metadata server answers as the Google service
account, fetches its access token, and creates or replaces (never applies,
which would keep the token in an annotation) the Secret `registry-token`, a
`kubernetes.io/dockerconfigjson` with one entry, `oauth2accesstoken` and the
token, for `registryToken.registry` (empty: `image.registry`'s host). Nothing
prints the token. That Secret is the install's pull secret
(`INFRARED_IMAGE_PULL_SECRET`): the operator writes its credential into Argo
CD's repository Secret for the chart (`argocd/infrared-oci-charts`) at every
pass, and the gitops template copies it to Substrate's namespaces every 5
minutes. The operator also gets `INFRARED_REGISTRY_TOKEN` and
`INFRARED_SUBSTRATE_REGISTRY`, `<image.registry>/substrate`, where Substrate's
images are copied by digest; the gitops template carries `registryToken` in the
`infrared` Application, so Argo CD's render keeps all of this.

`imagePullSecrets` and `imageCredentials` stay empty with it, and
`image.registry` and `gitops.chartRepository` must be on the token's registry
host; the chart refuses anything else. The Google side is made once, by a
person: the service account, `roles/artifactregistry.reader` on the repository,
and `roles/iam.workloadIdentityUser` for
`<project>.svc.id.goog[<release namespace>/registry-token]`.

### On AWS: ECR's token

```yaml
cloud: aws
registryToken:
  aws:
    region: us-east-1
    hostNetwork: true      # an EC2 node (k3s) whose instance metadata answers one hop
    # roleArn: arn:aws:iam::<account>:role/<name>   # IRSA on EKS instead
```

A control plane on EKS or EC2 sets `cloud: aws` (images and the chart from
darkshift's ECR) and `registryToken.aws.region`. The same objects render, and
each run writes ECR's token (`aws ecr get-login-password`, good for 12 hours),
with the user `AWS`, to the same Secret `registry-token`, as the pod's
identity: the IAM role `registryToken.aws.roleArn` through IRSA (the
ServiceAccount is annotated `eks.amazonaws.com/role-arn`), else the node's role,
reached on the host's network with `registryToken.aws.hostNetwork` where the
instance metadata answers only one hop. The role needs
`ecr:GetAuthorizationToken` and read on the repositories. The operator gets
`INFRARED_REGISTRY_TOKEN` as `{"aws":{"region":"us-east-1"},"registry":"<ecr host>"}`
(with `roleArn` and `"hostNetwork":true` when set, so the gitops template's
`infrared` Application keeps both after adoption). Set one kind of token: both together fail, and the
ECR host must be in the token's region. Since the gitops template does not carry
`cloud`, the ECR registry is handed to the operator with every pin
(`INFRARED_IMAGE_REGISTRY`, `INFRARED_IMAGES`), so Argo CD keeps it after it
adopts the release.

## The cloud identity

Orgs add their own cloud accounts to Infrared as `CloudAccount`s (infrared-docs-internal ADR 0033): a Google service account Infrared impersonates, or an AWS role it assumes, never a key. The operator checks each with a short Job that runs as the ServiceAccount `infrared-cloud`, which the chart always makes (its token unmounted) and which is the only identity that reaches an org's cloud. `cloudIdentity` says where its own credentials come from, and reaches the operator and the API as `INFRARED_CLOUD_IDENTITY`:

| Value | Control plane | What the chart does | What the cloud needs |
|---|---|---|---|
| `cloudIdentity.gcpServiceAccount` | GKE | Annotates `infrared-cloud` with `iam.gke.io/gcp-service-account` | `roles/iam.workloadIdentityUser` for `<project>.svc.id.goog[<namespace>/infrared-cloud]`; each org grants it `roles/iam.serviceAccountTokenCreator` on its own service account |
| `cloudIdentity.aws.roleARN` | EKS | Annotates `infrared-cloud` with `eks.amazonaws.com/role-arn` (IRSA) | Each org's role trusts that role for `sts:AssumeRole` |
| `cloudIdentity.aws.hostNetwork` | EC2 (k3s) | The check Jobs run on the host's network to reach the node's role | Each org's role trusts the node role |
| `cloudIdentity.aws.webIdentity` | Outside AWS | The check Jobs mount a projected token for `sts.amazonaws.com` | Each org's role trusts the cluster's OIDC issuer for `system:serviceaccount:<namespace>:infrared-cloud` |

Set at most one of the three under `aws`; `gcpServiceAccount` may stand beside any of them. Nothing set: no identity, and every cloud account fails its check.

## Sign-in, roles and git connectors

People sign in with Google or GitHub, take their roles from Google Workspace
groups, and link their git accounts to their Google user (infrared-docs-internal
ADR 0042). Most of it is Infrared's own objects, which the API writes and the
chart never renders: the cluster-scoped `BreakGlass`, `User` and `GitConnector`
(the CRDs ship in `crds/`), and the Secret `infrared-git-connectors`. The chart's
part is the API's settings below, each rendered only when set.

- **The root user**, the install's first platform admin, signs in with its email
  and password: its break glass, which works when Google is down. Its password
  lives in a vault outside Infrared. The API keeps only a bcrypt hash, in the
  `BreakGlass` named `root`, never in a Secret, and shows every use to platform
  admins in Access, Break glass. `signIn.password.enabled` still turns password
  sign-in off (ADR 0039).
- **Workspace groups as roles.** A team may name a Workspace group whose people
  hold its role when they sign in with Google. The API reads the groups as the
  Google service account `api.directory.serviceAccount` every
  `api.directory.interval`, impersonating it from its own Workload Identity: no
  key, and no annotation on the API's ServiceAccount, so its other Google calls
  stay as they are. A group whose last good read is older than
  `api.directory.maxAge` gives no role. With `api.directory.api: admin`, the
  default, a suspended person holds nothing. Until a platform-admin team of the
  platform org has a group that resolves someone, every Google sign-in from an
  allowed domain stays a platform admin, as under ADR 0039.
- **Git connectors.** People link their GitHub, GitLab and Gitea accounts through
  `GitConnector`s. An OAuth application's client secret is in the Secret
  `infrared-git-connectors` (key `<connector>.client-secret`), which the API
  writes in the release namespace and never returns. `gitea.browserURL` lets
  Infrared register one on the Gitea this chart runs (see "Gitea").
- **The install's own tools sign people in through Infrared** with
  `oidc.enabled` (infrared-docs-internal ADR 0053): see "Signing in to the
  install's tools through Infrared".
- **The password sign-in's limits** count a caller's failures by its address:
  the first `X-Forwarded-For` address, or the header `api.clientAddressHeader`
  names, such as `CF-Connecting-IP` behind Cloudflare. A caller can send any
  header, so name one only when the proxy in front sets it on every request.
- **The edge's proof** (`api.clientAddressProof.enabled`, off by default;
  workspace TODO 473, F4; infrared-docs-internal ADR 0066 D2): the API then
  believes `api.clientAddressHeader` only on a request that carries
  `X-Infrared-Edge-Proof` with the value of the Secret `<fullname>-edge-proof`
  (key `credential`; `infrared-edge-proof`), which a Gateway edge with
  Infrared's own host stamps on every request it takes for the API (the gitops
  template's HTTPRouteFilter `infrared-edge-proof`). It arms on the first
  request that carries the proof; until then the header counts as before.
  The API and the operator get `INFRARED_EDGE_PROOF_SECRET` and make the
  Secret themselves, 32 random bytes, base64url; no template renders it, and
  the extensions' locations clear the header. It needs
  `api.clientAddressHeader`: the render fails without it. To turn it off, turn
  this off first, so the API restarts without it before the edge stops
  stamping; never move the template back while it is on. To rotate the proof,
  replace the Secret's value in place, with no trailing newline; never delete
  the Secret, or every API request through the edge answers 500 until the API
  or the operator makes it again.

What Google needs for the directory, with no key anywhere:

| Where | What |
|---|---|
| The Google Admin console | The Workspace role Groups Reader, assigned to the service account |
| The service account's IAM policy | `roles/iam.workloadIdentityUser` for the Workload Identity principal of the API's ServiceAccount, `<fullname>-api` (`infrared-api`) in the release namespace |
| The service account's project | `admin.googleapis.com` enabled, for `api.directory.api: admin`; or `cloudidentity.googleapis.com`, for `cloud-identity`, the Cloud Identity API, which cannot tell a suspended person |

```yaml
api:
  directory:
    serviceAccount: infrared-directory@example-project.iam.gserviceaccount.com
  clientAddressHeader: CF-Connecting-IP   # only where every request comes through Cloudflare
  clientAddressProof:
    enabled: true                         # only where the edge stamps its proof (a Gateway edge with a host)
```

## The Installation's edge and previews

The operator writes `installation.edge` and `installation.previews` to the
Installation when it starts (`INFRARED_EDGE`, and `INFRARED_PREVIEWS` as JSON), each
only while the Installation's field is empty, and never overwrites one. So a
fresh install needs no patch afterwards, and a person's later change stands. Both
are empty by default, and then the chart renders exactly what it rendered before.

```yaml
installation:
  edge: gateway                      # or traefik; empty means traefik
  previews:
    domain: preview.example.com      # zone z answers at https://<z>.preview.example.com
    signInURL: https://infrared.example.com
```

A hosted plane whose tenants' environments live under a domain in another
Cloudflare zone than Infrared's own name, with a token that can touch that zone
alone (infrared-docs-internal ADR 0063: `<zone>.darkshift.cloud` beside
`saas1.darkshift.io`), keeps that token as `cloudflare-domain-api-token` in
`infrared-platform-tokens` and names the key in `previews.domainTokenKey`. On a
Gateway edge the gitops template then gives `*.<domain>` a certificate, an
origin issuer and an external-dns of their own on it, and keeps
`cloudflare-api-token` for Infrared's own name:

```yaml
installation:
  edge: gateway
  previews:
    domain: darkshift.cloud          # in a zone of its own
    signInURL: https://saas1.darkshift.io
    domainTokenKey: cloudflare-domain-api-token
```

with `--set-file platformTokens.cloudflareDomainApiToken=<file>` beside
`platformTokens.cloudflareApiToken` at install. On a plane whose
`infrared-platform-tokens` is the chart's `existingSecret`, the key is added to
that Secret instead.

A hosted plane can be reached through a Cloudflare Tunnel of its own instead of
its nodes' ports (infrared-docs-internal ADR 0064). `installation.tunnel` names
the tunnel, and the operator writes it to the Installation's `spec.tunnel`
(`INFRARED_TUNNEL`, as JSON) while that is empty. On a Gateway edge the gitops
template then runs cloudflared beside Envoy, binds no node's ports, gives the
edge a certificate from a certificate authority inside the cluster, and leaves
external-dns and Cloudflare's origin issuer out, so the plane needs no
Cloudflare token for its own names; its names are proxied CNAMEs to
`<id>.cfargotunnel.com`, made once by a person:

```yaml
installation:
  edge: gateway
  previews:
    domain: darkshift.cloud
    signInURL: https://saas2.darkshift.io
  tunnel:
    id: 6ff42ae2-765d-4adf-8112-31c55c1551ef   # the tunnel's UUID, lower case; not a secret
    # credentialsKey: cloudflare-tunnel-credentials   # the default
```

with `--set-file platformTokens.cloudflareTunnelCredentials=<the tunnel's
credentials file>` at install, written to `infrared-platform-tokens` as
`cloudflare-tunnel-credentials`. The file is JSON, so one trailing newline is
trimmed and nothing else, and the chart refuses one that is no JSON object with
a `TunnelID`, or whose `TunnelID` is not `installation.tunnel.id`, without
printing it. A `credentialsKey` other than the default names a key the chart
does not write, so it goes with `platformTokens.existingSecret`.

An install that serves zones' own addresses or custom hostnames, which the
tunnel alone does not serve yet, runs its tunnel beside the edge on the nodes'
own ports instead (infrared-docs-internal ADR 0090): with `mode: beside` the
gitops template keeps the edge as it is without a tunnel (host ports,
Cloudflare's Origin CA, external-dns) and adds cloudflared, so a name reaches
Envoy through the tunnel once its record is a proxied CNAME to
`<id>.cfargotunnel.com`, and through the nodes' ports until then. `publish:
true` then has external-dns write the edge's own names as CNAMEs to the tunnel.
`installation.previews.signInPrivate: true` keeps Infrared's own name off the
edge altogether, for an install whose people reach it through a private
ingress, such as a VPN's proxy; the sign-in URL stays the issuer and the
preview sign-in's address:

```yaml
installation:
  edge: gateway
  previews:
    domain: google.internal.darkshift.io
    signInURL: https://infrared.infrared-cp-google.private.darkshift.io
    signInPrivate: true                         # no listener, route or record for the name on the edge
  tunnel:
    id: 6ff42ae2-765d-4adf-8112-31c55c1551ef
    mode: beside                                # the edge stays on the nodes' own ports
    publish: true                               # external-dns points the edge's names at the tunnel
    hostnames:                                  # the other names on the tunnel, each by a route of its own
      - support.darkshift.io
      - hooks.darkshift.io
```

cloudflared gives Infrared's own name, each of `hostnames` and the previews
domain's wildcard a route of its own and answers 404 for any other name. Envoy
picks a listener by the TLS name a connection carries, and cloudflared reuses
a route's connections for any request that route takes, so every name with a
listener of its own needs its own route: list the names a gitops repo outside
the template serves on the edge, and a zone's own addresses and custom
hostnames before their records, or the custom hostnames' fallback origin, move
onto the tunnel. A name listed nowhere keeps the nodes' ports.

An install nothing outside its cluster may reach, such as install
conformance's throwaway one (infrared-docs-internal ADR 0100 D2), keeps its
Gateway edge inside the cluster with `installation.privateEdge: true`, which
the operator writes to the Installation's `spec.privateEdge`
(`INFRARED_PRIVATE_EDGE`) while that is off. The gitops template, from
`v0.1.44`, then renders the edge as behind a tunnel without cloudflared: Envoy
binds no node's ports, the edge's certificate comes from a certificate
authority inside the cluster, external-dns, external-dns-domain and
Cloudflare's origin issuer are left out, and no record is made, so a person
reaches a name by a port-forward:

```yaml
installation:
  edge: gateway                      # the private edge is a Gateway edge
  privateEdge: true
  previews:
    domain: conf-irgke-1127-1600.conformance.darkshift.io   # a name never published
    signInURL: https://conf-irgke-1127-1600.conformance.darkshift.io
```

The chart refuses it on any other edge, beside `installation.tunnel` or
`installation.previews.customHostnames`, and beside any Cloudflare credential
it holds (`platformTokens.cloudflareApiToken`, `cloudflareDomainApiToken` and
`cloudflareTunnelCredentials`), each with its reason and without printing the
credential: an install with a private edge holds none.

Like the rest of `installation`, these are written to the Installation only
while its field is empty: on an install whose `spec.tunnel` or `spec.previews`
is already set, changing them here changes nothing, and a person patches the
Installation's field instead (the operator hydrates the gitops repo again on
the change). None of them is a rollout flag: each is install configuration,
off by default (ADR 0061).

## The stores, the backup bucket and the components left out

Three settings the operator hands to the gitops template, which installs what
they name. All are empty by default, and then the chart renders exactly what it
rendered before.

```yaml
stores:
  enabled: true                      # INFRARED_STORES: one Postgres and one object store in the cluster
  singleNode: false                  # INFRARED_STORES_SINGLE_NODE: true on a cluster of one node
  objectStore:                       # the stores' objects outside the cluster; empty: SeaweedFS in it
    provider: ""                     # gcs: Google Cloud Storage, by Workload Identity, no key
    buckets: {registry: "", media: ""}
backup:                              # INFRARED_BACKUP, as JSON: all three, or none
  bucket: example-backup
  endpoint: https://s3.example.com
  region: us-east-1                  # the region S3 requests are signed for
  prefix: ""                         # empty: managementCluster.name
components:
  disabled: [infisical]              # INFRARED_DISABLED_COMPONENTS, as JSON
```

The bucket's key is two tokens, `platformTokens.backupAccessKeyId` and
`platformTokens.backupSecretAccessKey`, passed with `--set-file` (see "Secrets
from values"). The operator refuses to start on a malformed value and says
why. After Argo CD adopts the release, the gitops repo's `infrared` Application
has to carry the three settings, or the operator stops receiving them. The
bucket also seeds the Installation's `spec.backup.destination` (see "Backups").

A bucket in Google Cloud Storage takes no key: `backup.endpoint` is
`https://storage.googleapis.com`, `backup.region` the bucket's location (such
as `us-central1`), and whatever reaches the bucket does so as its own
identity, granted the bucket's role outside Infrared (Workload Identity on
GKE): the ServiceAccounts `infrared-backup`, `infrared-restore` and
`infrared-gitea-restore`, the operator's and the API's, all in the release
namespace. The chart then mounts no key in the restore Jobs, refuses
`platformTokens.backupAccessKeyId` and `.backupSecretAccessKey`, and refuses
`backup.postgres.archive`, which Barman writes through S3 with a key. The
operator seeds the destination as provider `gcs` with credentials of kind
`serviceAccount`.

### Substrate's test actors

With the stores and a registry, the gitops template can run Agent Substrate
(when the operator's preflight says the cluster can host it). Its two test
actors, `counter-v1` and `sandbox-v1`, exist only for the template's counter
test and fence check, and `sandbox-v1` runs any command it is sent. So they are
off by default: with `stores.enabled` and `registry.address`, the chart adds
`substrate-test-actors` to the components it hands the operator
(`INFRARED_DISABLED_COMPONENTS`), and the template leaves them out. Turn them
on for those checks with:

```yaml
substrate:
  testActors: true                   # the template makes counter-v1 and sandbox-v1
```

The gitops repo's `infrared` Application carries `substrate.testActors: true`
once the template sees them on, so adoption keeps them.

## The code index

```yaml
codeIndex:
  enabled: true                      # INFRARED_IMAGES gains code-index: the gitops template runs the code index
  knowledge:                         # its record, which the install writes into infrared-platform-tokens
    url: https://github.com/example-org/knowledge.git
    ref: main                        # empty: main
  image:                             # the chart's own pin by default
    tag: one-install-<short sha>     # a build of darkshiftio/infrared-codeindex
    digest: sha256:...
```

Infrared's code index: Zoekt and the code service, behind infrared-api's code
endpoints. The chart renders nothing of it. On, it hands the code index's image
to the operator among Infrared's own (`INFRARED_IMAGES`, key `code-index`), and
the gitops template runs it in the namespace `code-index`, at
`http://code-index.code-index.svc:8080`, which only infrared-api's pods reach.
The template names the image `<image.registry>/infrared-codeindex`, so with the
code index on the image registry, the cloud's default included, is always handed
to the operator; it needs a tag or a digest: the chart refuses to render without
either. Off, the
default, changes nothing.

Its record and its credential come from the install, through the platform's
tokens, so a fresh install or a restore brings the code index up with both and
no step by hand. With `codeIndex.enabled`, `infrared-platform-tokens` holds five
keys more, which the gitops template copies into the namespace `code-index`
through the ClusterSecretStore `infrared-platform`:

| Key | From | Copied to |
|---|---|---|
| `code-index-knowledge-url`, `code-index-knowledge-ref` | `codeIndex.knowledge.url` and `.ref` (empty: `main`): the knowledge repository the code index reads its manifest of repositories and its repo cards from | Secret `code-index-settings`, keys `knowledge-url` and `knowledge-ref` |
| `code-index-github-app-id`, `code-index-github-app-installation-id`, `code-index-github-app-private-key` | `platformTokens.codeIndexGithubAppId`, `.codeIndexGithubAppInstallationId` and `.codeIndexGithubAppPrivateKey`: a GitHub App whose installation may read the private repositories, from which the code index mints read-only installation tokens | Secret `code-index-credentials`, keys `github-app-id`, `github-app-installation-id` and `github-app-private-key` |

The App's three go together, need `codeIndex.enabled`, and are passed with
`--set-file` (the IDs also with `--set-string`); from SSM, on a pipe:

```bash
ssm() { aws ssm get-parameter --profile <profile> --name "$1" --with-decryption --query Parameter.Value --output text; }
helm install ... \
  --set-file platformTokens.codeIndexGithubAppId=<(ssm /path/to/app-id) \
  --set-file platformTokens.codeIndexGithubAppInstallationId=<(ssm /path/to/installation-id) \
  --set-file platformTokens.codeIndexGithubAppPrivateKey=<(ssm /path/to/private-key)
```

Without an App the three keys are written empty, and the code index reads
public repositories only, so a private knowledge repository is out of its reach
too. Wherever the
chart renders the Secret with the code index on, it refuses a missing
`codeIndex.knowledge.url`; the record alone, with no token, renders it too. With
`platformTokens.existingSecret`, the Secret made by hand holds the five keys,
the App's three empty for none.

The chart writes the record and the App only at the install. Once Argo CD
adopts the release, the gitops repo's `infrared` Application carries `codeIndex`
and `platformTokens.existingSecret: infrared-platform-tokens`, so Argo CD's
render never makes the Secret again, even with the record in the org's values
file. A later change to the record or the App goes into the Secret, as a
token's does: External Secrets copies it within the hour, and the code index
reads its record again every hour and its credential at every use.

## The install's own registry

```yaml
registry:
  address: 10.43.0.50:5000           # INFRARED_REGISTRY, operator and API: host and port, no scheme
```

The registry inside the cluster (Zot), as builds and nodes reach it. The
operator then keeps a registry user, rule and push credential per
organization, builds each organization's Products as its own builder, lets a
step whose AgentRole may publish push under `<org>/<product>`, and hands the
address to the gitops template, which runs the registry. Empty, the default,
renders nothing and changes nothing. As with the stores, the gitops repo's
`infrared` Application has to carry it once Argo CD adopts the release.

A Product's builds keep a cache there, as an image beside the Product's own,
tagged `cache` or `cache-<something>`. `registry.buildCacheLimit`, such as `2Gi`,
is how large one may grow: once an hour the operator deletes a cache that is
larger, and an event on the Organization (`BuildCacheDeleted`) says which. The
Product's next build makes a new cache and takes longer once. Set it well above
what a build makes from nothing, or the cache goes after every build. After
adoption it belongs in the install's values file, as `api.flags` does, since the
`infrared` Application does not carry it.

## Backups

Each backup is one artifact, `<prefix>/backups/<stamp>.irbackup`, encrypted with
age to every recipient, with a clear manifest `<stamp>.json` beside it, written
straight to the backup bucket outside the cluster: Infrared's own objects,
Gitea's dump and a dump of each consumer database of the platform's Postgres.
The setting is the Installation's `spec.backup`, which a platform admin changes
in Infrared (Settings, Backups); the chart's `backup` values only seed it, once,
while it is empty. Every field is empty by default, which keeps its default, so
an install that sets nothing renders what it rendered before; with no recipient
no backup is made. Schedules are UTC and retentions whole days.

```yaml
backup:
  bucket: example-backup             # with endpoint and region, as above: INFRARED_BACKUP
  prefix: ""                         # the path in the bucket; empty: managementCluster.name
  schedule: "5 * * * *"              # a backup; the rest is INFRARED_COPIES
  mirror: {schedule: "17 * * * *"}   # the buckets' mirror, which the gitops template runs
  retention: 7d                      # each backup, and what the mirror replaced
  recipients: [age1...]              # public keys only; empty makes no backup
  postgres: {archive: false}         # Barman's WAL archive besides the dumps; off
registry:
  retention: {untaggedAfter: 24h, keepTags: ["^v[0-9]"], keepNewest: 10, gcInterval: 1h, gcDelay: 1h}
```

The chart hands them to the operator as JSON in the Installation's own shape:
`INFRARED_BACKUP` the bucket (`{"bucket", "endpoint", "region"}`, and `"prefix"`
when set), `INFRARED_COPIES` the rest (`{"schedule", "mirror": {"schedule"},
"retention", "recipients", "postgres": {"archive"}}`, each only when set). The
gitops template carries them in its `infrared` Application under `backup`, so
they survive Argo CD's adoption, and `registry.retention`
(`INFRARED_REGISTRY_RETENTION`) the same way.

The chart renders no CronJob. The operator writes the backup's,
`infrared-backup`, from `spec.backup`, and runs a backup on request; its Jobs,
`infrared-backup-<stamp>`, export Infrared's objects as the ServiceAccount
`infrared-backup`, which the chart renders always, because the destination and
the recipients can be set in Infrared after the install. It may read and
nothing more. The bucket's key stays in `infrared-platform-tokens`. Any one
recipient's private key opens a backup; it is never a value: see "Restore at
install".

## Restore at install

An install restores itself from one of the backup bucket's backups, made by an
install of the same name, before anything acts on them. The person who holds the age key
makes its Secret first, then installs with the usual values:

```bash
kubectl create namespace infrared
kubectl -n infrared create secret generic infrared-backup-identity \
  --from-file=identity="$HOME/path/to/age-identity"
helm install infrared oci://ghcr.io/darkshiftio/charts/infrared --version <version> \
  -n infrared -f values.yaml <the usual --set-file tokens> \
  --set restore.enabled=true --set gitea.replicaCount=0   # [--set restore.point=20261006T010500Z | --set restore.from=2026-10-03T05:00:00Z]
```

The identity is a Secret, never a value: Helm keeps every value in its release
record, which outlives the restore. `restore.enabled` needs `stores.enabled` and a
backup bucket, and with Gitea `gitea.replicaCount=0`: the chart refuses the install
without them. `restore.point` names one backup by its stamp (what `ir restore
--backup-artifact` passes); `restore.from` takes the newest complete backup at or
before a time; neither, the newest; never both. It then renders:

| What | Name | Does |
|---|---|---|
| `INFRARED_RESTORE` (`{"point": ...}`, `{"from": ...}` or `{}`) | the operator, the API | the operator starts no controller and the API no setup wizard and no run until the restore allows |
| Job | `infrared-restore`, ServiceAccount, ClusterRole and ClusterRoleBinding of the same name | the operator's `restore` mode: picks the backup, writes the ConfigMap `infrared-restore` (phase `Planned`), waits for Gitea's restore, starts Gitea, restores Infrared's objects (phase `ObjectsRestored`), then the platform's Postgres (below) and marks `postgres` in the ConfigMap `stores/restore-stores` |
| Its sidecar `postgres` | a native sidecar of the same pod (an init container with `restartPolicy: Always`), from `restore.postgresImage` | waits for the restore container to decrypt each consumer database's dump into the memory-backed emptyDir `postgres-restore` (`/restore/postgres`: `<database>.dump`, a `.pgpass` and then `ready`, whose first line is `point <stamp>` and each later line `<database> <role>`), then restores each into the empty Postgres at `postgres-rw.stores.svc` as that database's role, `pg_restore --no-owner --role=<role>`, in one transaction with a note on the database, and writes `done` (or `failed`, with the reason). A database that holds tables and no note of this restore is refused; one with the note is left as it is, so a retry restores nothing twice. The pod's outcome is the restore container's exit code alone |
| Job (with Gitea) | `infrared-gitea-restore`, ServiceAccount, Role and RoleBinding of the same name | the operator's `gitea-restore` mode: fills Gitea's empty volume from the Gitea dump the plan names, as Gitea's user, reading the plan alone |

The operator finishes the restore (phase `Complete`) once the gitops template has
brought the stores back, and then deletes the Secret `infrared-backup-identity`,
both Jobs and both bindings, so no restore right outlives it. The ClusterRole and
the ServiceAccounts stay, inert. Argo CD's render carries no `restore`, so it
renders none of this.

## Gitea

`gitea.enabled: true` runs Gitea in the release namespace as the forge for the
install's orgs: the chart's one dependency, the gitea chart 12.7.0 with Gitea
28.5.0 (`docker.gitea.com/gitea:28.5.0-rootless`, by digest). It is off by
default, and then the chart renders exactly what it rendered before. Everything
under `gitea:` but `enabled` and `browserURL` is the gitea chart's own values,
preset for one pod:

| What | Preset |
|---|---|
| Names | Deployment `gitea`, Service `gitea-http` (ClusterIP, port 3000), claim `gitea-shared-storage` |
| Pod | One, replaced with `Recreate`; non-root, no privilege escalation, every capability dropped |
| Data | SQLite with a write-ahead log (see "The database"), the repositories and the LevelDB queue on one ReadWriteOnce volume of `gitea.persistence.storageClass` (the cluster's default when empty) and `gitea.persistence.size` (10Gi); an in-memory cache and sessions |
| Access | No Ingress and no SSH; sign-in required to see anything, no self-registration, basic auth on (the API mints tokens with it); `ROOT_URL` `http://gitea-http.infrared.svc.cluster.local:3000/`, or `gitea.browserURL` with a trailing slash |
| Off | The gitea chart's PostgreSQL, PostgreSQL HA, Valkey, Valkey cluster and test pod; Gitea Actions and the package registry (`gitea.gitea.config.actions.ENABLED` and `.packages.ENABLED`, `true` to turn one on), since Infrared registers no runner and keeps no package there, and a workflow with no runner leaves its commit's status pending |

With it on, the operator and the API get `INFRARED_GITEA_URL`,
`http://gitea-http.<release namespace>.svc.cluster.local:3000`, and the API
`INFRARED_GITEA_ADMIN_SECRET: infrared-gitea-admin`. Gitea's site admin is that
Secret (see "Generated Secrets"): the chart generates it once, Gitea creates the
admin from it and resets the admin's password to it at every start, and the API
reads it at the setup wizard's forge step to make an org's bot user. Installed in
a namespace other than `infrared`, set `gitea.gitea.config.server.ROOT_URL` to
match: Gitea 28 takes its host from it and no longer reads `DOMAIN`.

`gitea.events.enabled` sends Gitea's events to the API (workspace TODO 244).
The API listens for them on a port of its own, `events` (18091, one helper,
`infrared.apiEventsPort`), that only Gitea's pods reach where the fence is on,
and the operator keeps one hook, `infrared-events`, on each org's Gitea
organization, delivering there. Gitea may then deliver to a private address on
that port alone, and waits 15 seconds for an answer; the allow entry is read by
Gitea's other outbound calls too, which may so reach a private address on
18091. Off, the two entries of `additionalConfigFromEnvs` are Gitea's defaults.
An install that sets its own `additionalConfigFromEnvs` list replaces both, as
it replaces the rest. The two entries change Gitea's pod, so the upgrade that
brings them restarts Gitea once.

`gitea.browserURL` is the address browsers open this Gitea at, if they can
(`INFRARED_GITEA_BROWSER_URL`, rendered only when set, and refused without
`gitea.enabled`). Gitea's `ROOT_URL` follows it, with a trailing slash, so the
links Gitea makes open in a browser: `gitea.gitea.additionalConfigFromEnvs` sets
`GITEA__SERVER__ROOT_URL`, through the gitea chart's `tpl`, to it, or with it
empty to the preset above, exactly as before. Argo CD, kpack, the operator and
the API keep reaching Gitea at its Service (`INFRARED_GITEA_URL`). With it, a
platform admin can have Infrared register an OAuth application on this Gitea as
its site admin, a managed git connector people link their Gitea accounts with
(see "Sign-in, roles and git connectors"). Linking goes through the browser, and
Gitea answers browsers at its own `ROOT_URL`, so the two name the same address.
A Gitea only the cluster reaches leaves it empty, and the API refuses that
connector.

```yaml
gitea:
  enabled: true
  persistence:
    storageClass: linode-block-storage-retain   # on Linode: the volume outlives its claim
    size: 10Gi
```

**The volume.** The claim carries `helm.sh/resource-policy: keep` and
`argocd.argoproj.io/sync-options: Prune=false,Delete=false`: neither uninstalling,
turning Gitea off nor deleting the Application deletes it, and with a Retain class
the volume outlives even the claim. Deleting it is a person's decision.

**The database** is SQLite with a write-ahead log
(`gitea.gitea.config.database.SQLITE_JOURNAL_MODE: WAL`), so reads go on while
one writes. With SQLite's default journal, a write committed while Gitea goes
through its pull mirrors stops Gitea for 20 seconds: every request waits, and
some are refused. Gitea turns an existing database over at its next start, and
the hourly backup reads it as before. Every process that opens the database must
run on the node that holds the volume, which ReadWriteOnce block storage
ensures. On a network file system such as NFS set `SQLITE_JOURNAL_MODE: DELETE`.
To go back, set `DELETE` as well: the database keeps its mode, so taking the line
out changes nothing.

**After Argo CD adopts the release** the gitops template's `infrared`
Application carries `gitea.enabled`, `giteaAdmin.existingSecret` and, on Linode,
the volume's class, so Argo CD renders every object of Gitea's exactly as the
install did (`make verify` compares them) and never a new admin password. It does
not carry the size: a size other than 10Gi goes in the gitops repo's
`registry/clusters/<cluster>/values/infrared.yaml` as well, or Argo CD would try
to shrink the claim, which Kubernetes refuses.

The gitea chart is not committed: `make deps` (`hack/deps.sh`) vendors it into
`charts/infrared/charts/` with `helm dependency build`, at the version in
`Chart.lock`, and checks the archive's sha256. `make verify`, `lint`,
`template` and `package` run it, and so does the publish workflow.

## Signing in to the install's tools through Infrared

`oidc.enabled` makes infrared-api the OpenID Connect provider of the install's
own tools (infrared-docs-internal ADR 0053). Its issuer is the Installation's
`spec.previews.signInURL` with `/api/v1/oidc`. People sign in to Infrared as
they do today, Google first, and a tool's role for them comes from Infrared's
access groups. It is off by default, and then the chart renders what it rendered
before, but for the inert pieces of Gitea's below. The API makes and keeps the
signing key and each client's secret itself: the Secrets `infrared-oidc-signing`
and `infrared-oidc-gitea` in the release namespace, `infrared-oidc-grafana`
in `monitoring`, and `infrared-oidc-argocd` in `argocd` (labelled
`app.kubernetes.io/part-of: argocd`, so that Argo CD reads it). The chart never
renders them, and they are not in the backup.

| Value | The API | The operator |
|---|---|---|
| `oidc.enabled` | `INFRARED_OIDC=true` | `INFRARED_OIDC=true` |
| `oidc.grafanaURL` | `INFRARED_OIDC_GRAFANA_URL`: the client `grafana` | `INFRARED_OIDC_GRAFANA_URL`, which the gitops template signs people in to Grafana with |
| `oidc.argocdURL` | `INFRARED_OIDC_ARGOCD_URL`: the client `argocd` | `INFRARED_OIDC_ARGOCD_URL`, which the gitops template signs people in to Argo CD with |
| `oidc.mcpURL` | `INFRARED_OIDC_MCP_URL`: the public client `mcp`, and the audience of its access tokens | nothing; infrared-mcp gets `INFRARED_MCP_CODE_URL` with `oidc.enabled` |
| `gitea.browserURL` | `INFRARED_GITEA_BROWSER_URL`: the client `gitea` | nothing: Gitea's sign-in is this chart's |

**Grafana** is the gitops template's, in its `victoria-metrics-k8s-stack`
Application: with `oidc.enabled`, `oidc.grafanaURL` and the Installation's
sign-in URL, Grafana signs people in through Infrared, and its local `admin`
keeps its password as break glass.

**Argo CD** is the gitops template's too, in its `argocd` Application: with
`oidc.enabled`, `oidc.argocdURL` and the Installation's sign-in URL, Argo CD
signs people in through Infrared as the client `argocd`, whose redirect URI is
`<argocdURL>/auth/callback`; the group `platform-admin` is its admin, no one
else holds a role, and its local `admin` stays as break glass (workspace TODO
364).

**Gitea** signs people in through Infrared when `oidc.enabled`,
`gitea.browserURL` and `installation.previews.signInURL` are all set. Gitea
starts whatever Infrared's state is, so the gitops repo it holds can always
sync. It is made of three pieces:

- **The ConfigMap `infrared-gitea-sign-in`**, rendered with `gitea.enabled`. It
  holds no key unless all three are set; then it holds:
  - `ENABLED` and `DISCOVERY_URL`, the issuer's
    `/.well-known/openid-configuration`;
  - `ADMIN_GROUP`, `oidc.giteaAdminGroup`: the value of the claim `groups` whose
    holders are Gitea's site admins. Gitea sets each person's admin flag from it
    at every sign-in, taking it away from whoever no longer holds the value; empty,
    it changes nobody's;
  - Gitea's settings by `<section>.<KEY>`: `service` `DISABLE_REGISTRATION=false`,
    `ALLOW_ONLY_EXTERNAL_REGISTRATION=true` and `SHOW_REGISTRATION_BUTTON=false`;
    `oauth2_client` `ENABLE_AUTO_REGISTRATION=true`, `USERNAME=nickname`,
    `ACCOUNT_LINKING=disabled` and `UPDATE_AVATAR=false`; `openid`
    `ENABLE_OPENID_SIGNIN=false` and `ENABLE_OPENID_SIGNUP=false`;
    `session.SESSION_LIFE_TIME=43200` (12 hours); `security.LOGIN_REMEMBER_DAYS=1`.
- **`gitea.gitea.additionalConfigFromEnvs`** reads each setting from the
  ConfigMap with `optional: true`, so with a key absent Gitea keeps its preset.
- **`gitea.postExtraInitContainers`**, the step `configure-infrared-sign-in`,
  runs after the gitea chart's own init containers, with `configure-gitea`'s
  image, env, mounts, securityContext and resources (`make verify` compares
  them). It never fails the pod:
  - with sign-in off, it ends at once;
  - on, it waits up to two minutes for the client's Secret `infrared-oidc-gitea`,
    an optional volume the kubelet fills once the API writes it, and for
    Infrared's discovery to answer;
  - it then adds, or updates, the OAuth2 source `infrared` (`openidConnect`, the
    client `gitea`, the claim `groups`, and `oidc.giteaAdminGroup`, by default
    `platform-admin`, as site admins);
  - if either never came, or Gitea refused, it logs a warning and Gitea starts
    without it, to register again at its next start. It never prints the
    secret.

Gitea reads the ConfigMap only when it starts. A change of `gitea.browserURL`
changes Gitea's pod (its `ROOT_URL`), which restarts Gitea. After a change of
only `oidc.enabled`, `oidc.giteaAdminGroup` or the sign-in URL, restart it:
`kubectl --context <cluster> -n <namespace> rollout restart deployment/gitea`.
Turned off, Gitea's `DISABLE_REGISTRATION` returns to its preset at the next
start. The other settings stay in `app.ini`, which the gitea chart edits in
place, and the source `infrared` stays in Gitea's database; without Infrared's
client neither lets anyone in, and `gitea_admin` keeps working.

An install that sets its own `gitea.gitea.additionalConfigFromEnvs`,
`gitea.postExtraInitContainers` or `gitea.extraVolumes` replaces this chart's
list, since Helm replaces lists. localred sets its own
`additionalConfigFromEnvs` (its `ROOT_URL` from its ConfigMap `localred-gitea`),
so its Gitea runs without Infrared's sign-in; the step stays and does nothing.
`postExtraInitContainers` and `extraVolumes` go together.

## Extensions

`ui.extensions` adds services the org runs to the UI: each gets a rail item
and a proxy behind Infrared's sign-in. The list is empty by default, and then
the chart renders exactly what it renders without it.

```yaml
ui:
  extensions:
    - id: back-office         # ^[a-z][a-z0-9-]{1,30}$
      title: Back Office
      icon: book              # puzzle (default), book, wallet, receipt, users, key, landmark, scroll, life-buoy
      upstream: back-office.back-office.svc.cluster.local:8080   # FQDN:port
      paths: [v1, ui]         # the default
      proxySecret:
        existingSecret: infrared-ext-proxy-back-office   # key `secret`, its own
      roles:                  # optional: the extension's roles, held by Workspace groups
        admin: [leadership@example.com]
```

With extensions set, the chart renders ConfigMap `<fullname>-ui-extensions`
(`extensions.json`, `http.conf`, `server.conf`), mounts it read-only at
`/etc/infrared-ui/extensions/`, sets each extension's proxy secret from its
Secret (`INFRARED_EXT_PROXY_SECRET_<ID>`, the id in capitals with `-` as `_`),
and annotates the pods with the ConfigMap's checksum so they roll when it
changes. The UI's nginx then:

- serves `/extensions.json`: `id`, `title`, `icon` and `entry` of each
  extension, with its `badge` and its `simple` where set, nothing else (`[]`
  without extensions);
- proxies `/ext/<id>/<path>/` to `<upstream>/<path>/` for each declared path,
  once the API's `GET /v1/auth/check` accepts the session cookie. A GitHub
  login passes: a GitHub sign-in's, or the one a person signed in with Google
  has linked (ADR 0042). It goes upstream as `X-Infrared-Github`. Behind the
  API's rollout flag `slotGoogleIdentity`, so does a person signed in with
  Google who linked none, when they are in a Workspace group
  `api.slotGoogleGroups` lists: they go upstream as `X-Infrared-User`, their
  User's name (`google-` and Google's subject, no address), and the check
  answers with one of the two headers, never both and never neither. Either
  goes with `X-Infrared-Proxy-Secret`, that extension's own. An empty value
  sends no header and replaces the browser's own, so a browser can set neither.
  The browser's `Cookie` and `Authorization` never go, and the upstream's
  `Set-Cookie` never reaches the browser;
- answers 404 for anything else under `/ext/<id>/`, and 502 while an upstream
  is down or does not resolve.

**Roles from Workspace groups** (infrared-docs-internal ADR 0020, its update of
2026-12-11). An extension's `roles` map each role word of its own to the
Workspace groups whose active people hold it: at most eight roles for an
extension, five groups for a role and twenty groups in all, each address in
lower case. A word is never `true` or `false`: YAML makes those of an unquoted
`on`, `off`, `yes`, `no`, `y` or `n`, so the render refuses both. The words go
to the API alone, as `INFRARED_EXTENSION_ROLES`, and never into
`/extensions.json`. Two things follow in nginx:

- The extension's locations ask the check through a location of their own,
  `/_ext_auth/<id>`, which names the extension to the API as the query
  parameter `extension`. Only the chart sets it: an auth subrequest carries no
  query of the browser's. An extension with no roles asks as before.
- Every extension location, with roles or without, sends `X-Infrared-Roles` as
  the check answered it, beside the header that names the person. An empty
  value sends no header and replaces the browser's own, so from this chart on
  a browser can never set it.

While the API's rollout flag `extensionRoles` is on
(`api.flags.extensionRoles: true`; the chart has no value for it), the check
answers a person signed in with Google with the role words whose groups they
are in, sorted and comma-joined, such as `admin` or `admin,viewer`, and passes
such a person who linked no GitHub login by `X-Infrared-User`, in a group
`api.slotGoogleGroups` lists or not. The directory (`api.directory`) reads each
group, mapped by a team or not, only while the flag is on: listing roles
changes nothing the API does until it is, and roles count from the
directory's next read after it goes on. A person taken out of a group loses
its role within about the directory's interval, a suspended person holds
none, and a read older than its max age gives nobody a role. From then a
role's group is read like a team's: one that was read and can no longer be
holds back every person's checked time, and with it team sync, until it is
read again or taken out of these values, so take a group out here before
deleting it. With the flag off the check sends no roles. What a word lets a
person do is the extension's to decide: it takes `X-Infrared-Roles` only
beside its proxy secret. Set `roles` only once the
release that carries this chart is Synced: an older chart's schema refuses the
key, and an older chart's nginx would pass a browser's own `X-Infrared-Roles`
to the extension, so an extension reads the header only on an install at this
chart or newer.

`upstream` is a fully qualified name, because nginx's resolver ignores search
domains. Each proxy secret's value is 32 or more of `A-Z a-z 0-9 _ -` (one
trailing newline is ignored), and the UI refuses to start without one, or when
two extensions' values are the same. The UI reads them only at start, so
restart the UI Deployment after rotating one; the extension checks the same
value. Make the Secret before the values name it: the kubelet does not start a
UI pod whose Secret is missing, so its rollout waits, the old pod serving.

**One proxy secret per extension** (the incident response's Fix plan, C30).
Each extension's `proxySecret` names a Secret in the release namespace that no
other extension names, so whoever reads one extension's copy cannot present a
login to another. The render fails when two extensions name the same Secret
and key, and when one names the shared one's. It needs an infrared-ui whose
`bin/start-nginx` fills in an extension's own secret; an older one refuses to
start with it, and the rollout waits with the old pod serving.

`ui.extensionsProxySecret` is the one secret every extension shared before:
deprecated, and dropped in a later release. An extension without a
`proxySecret` still gets it (`INFRARED_EXT_PROXY_SECRET`), and with every
extension on it the chart renders exactly what it rendered before. To move an
extension to its own without a moment of 401:

1. Make its Secret, a new random value, never printed:

   ```bash
   openssl rand -hex 32 | kubectl --context <cluster> -n infrared create secret generic infrared-ext-proxy-<id> \
     --from-file=secret=/dev/stdin --dry-run=client -o yaml | kubectl --context <cluster> apply --server-side -f -
   ```

2. Have the extension accept both values: the new one as its proxy secret and
   the one the UI sends now beside it (Infrared's own extensions take it as
   `<APP>_PROXY_SECRET_PREVIOUS`). An extension that takes one value answers
   401 from step 3 until it has the new one.
3. Name the Secret in the extension's `proxySecret`; the UI rolls and sends it.
4. Take the old value away from the extension. Once no extension is left on
   it, drop `ui.extensionsProxySecret` from the values and delete its Secret.

An extension may put a count on its rail item with `badge`, such as how many
Support conversations need a person (infrared-docs-internal ADR 0020, its
update of 2026-11-15):

```yaml
ui:
  extensions:
    - id: support
      title: Support
      icon: life-buoy
      upstream: support.support-prod.svc.cluster.local:80
      badge:
        path: /ext/support/v1/summary   # a GET under one of its paths, no query
        field: needsPerson              # the answer's top-level field
        label: waiting for a person     # optional, read after the number; default "waiting for you"
        alert:                          # optional: a banner from the same answer
          field: waiting
          label: conversations waiting for a reply in Support
          labelOne: conversation waiting for a reply in Support   # optional, for a count of 1
```

The chart passes the badge on in `/extensions.json` as set, its label trimmed,
and refuses a `path` under none of the extension's paths, so its locations are
the same with a badge as without. While the rollout flag `extensionBadges` is
on (declared in infrared-api, set with `api.flags`), the UI sends `GET <path>`
through the extension's own location, signed in as the person like any other
request there, once a minute while the page is visible, and shows `field` on
the item when it is a whole number above 0. Any other answer, or none, shows
no count. With the flag off the UI asks nothing.

A badge may carry an `alert` (workspace TODO 676): a banner across the UI from
the same answer, so it asks nothing more. While the rollout flag
`extensionBanners` is on as well, the UI shows the answer's `field`, when it
is a whole number above 0, as the number and `label` (`labelOne` when it is
1), with a link that opens the extension. Only the people the rail lists the
extension for see it, never on the extension's own pages. A person may
dismiss it for the browser session; it shows again once the count rises above
the number dismissed. The chart passes the alert on as set, its labels
trimmed, and refuses a key it does not know.

An extension may be listed in the simple view's rail too, with `simple: true`
(infrared-docs-internal ADR 0076, item 1, and ADR 0020, its update of
2026-11-30):

```yaml
ui:
  extensions:
    - id: back-office
      title: Back Office
      icon: landmark
      upstream: back-office.back-office-prod.svc.cluster.local:80
      simple: true            # optional, default false
```

The simple view's rail lists Products, Changes and You, and no extension. While
the rollout flag `simpleViewExtensions` is on (declared in infrared-api, set
with `api.flags`), the UI lists after Changes, with no count, each extension
whose entry sets `simple: true` and that the signed-in person may open: the
probe of its entry the full rail makes, so a person it refuses sees nothing. An
extension's page opened from there has no band back to the simple view. The
chart passes `simple` on in `/extensions.json` only when it is true, and leaves
nginx as it is, so the locations are the same with it as without; the UI's
checksum of the ConfigMap changes, so it rolls. With the flag off the simple
view lists no extension, as before, and the full view lists every extension
either way.

## Upgrading

Before Argo CD adopts Infrared: `helm upgrade infrared oci://ghcr.io/darkshiftio/charts/infrared --version <v> -n infrared --reuse-values`.

**After Argo CD adopts Infrared** (the gitops repo's `registry/clusters/<cluster>/components/infrared.yaml`
Application is Synced/Healthy), do not run `helm upgrade`: Argo CD would revert it.
Upgrade with a pull request in the gitops repo that changes the Application's
`targetRevision` (chart version) and, if needed, the image pins (`tag` + `digest`).

CRDs ship in `crds/`. Helm installs them but never upgrades them; Argo CD applies
them on every sync (the gitops template syncs the `infrared` Application with
`ServerSideApply=true`). On a helm-managed install, upgrade CRDs with
`kubectl apply --server-side -f charts/infrared/crds/` before `helm upgrade`.

**Flags** (`api.flags`, infrared-docs-internal ADR 0058) go in the install's values
file in its gitops repo, `registry/clusters/<cluster>/values/infrared.yaml`, as
`infrared-core.api.flags.<key>` where the umbrella chart `infrared` wraps this one.
Argo CD renders them into the ConfigMap `infrared-flags`, and the API reads it
within 15 seconds, with no rollout. A self-hosted install may set any flag in its
values file, so a flag never opens anything the licence withholds, or anything
unsafe: what an install may use stays the licence's to decide. A key an older
chart's schema refuses stops the Application rendering: `api` takes no key its
schema does not name, so a chart before 0.1.0-alpha.214 refuses `api.flags` as an
additional property. A plane's `api.flags` therefore goes into its values file
only after the pin to a chart with `api.flags` is Synced.

## Values

| Key | Default | Description |
|---|---|---|
| `nameOverride` | `""` | Overrides the chart name in resource names |
| `fullnameOverride` | `""` | Overrides the resource name prefix (`infrared` for a release named infrared) |
| `managementCluster.name` | `infrared-mgmt` | Management cluster name (`INFRARED_CLUSTER_NAME`) |
| `managementCluster.egressAddresses` | `[]` | The addresses this cluster reaches the internet from (`INFRARED_MANAGEMENT_EGRESS`, operator), such as a Cloud NAT's static address on a cluster with private nodes (infrared-iac-modules `gcp/gke-cluster` output `cloud_nat_ips`): a conformance run's new cluster admits them to its API before the nodes' external addresses (workspace TODO 461). Addresses or CIDRs, public and no wider than /24 or /56. Empty: the nodes' external addresses, as before |
| `externalURL` | `""` | The API's public base URL, ending in `/api` (for example `https://infrared.example.com/api`), if exposed (`INFRARED_EXTERNAL_URL`, api). Usually unnecessary: Infrared works it out from the request |
| `signInGate.hosts` | `[]` | The install's own tools that a router on its private network puts behind Infrared's sign-in (`INFRARED_SIGN_IN_GATE_HOSTS`, api, comma-joined): darkshiftio/private-access, whose route with `signIn` asks the API's preview check before each request; the router is not part of this chart. Host names, lower case, with no scheme, port, path or wildcard, each once, at most 100, such as `docs-internal.infrared-cp-google.private.darkshift.io`. Each belongs to the platform org: a person with a role there gets a pass and a cookie for that name alone, and passes while they hold the role. Infrared's own sign-in host stops the API at start. Empty: no tool is behind it, and nothing renders |
| `signIn.password.enabled` | `true` | The root user's email and password sign-in, its break glass (`INFRARED_SIGN_IN_PASSWORD`, api): its password lives in a vault outside Infrared, which keeps only a bcrypt hash, in the BreakGlass `root`. `false` turns it off once Sign in with Google has worked on the install with its configured client; until then the password keeps working, so this value never locks everyone out. Deleting the ConfigMap `infrared-sign-in` turns it back on until the next Google sign-in. See "Sign-in, roles and git connectors" |
| `api.callersURL` | `""` | Where callers outside the install reach its API (`INFRARED_CALLERS_URL`; workspace TODO 745), `https` with no path (plain `http` for localhost alone), a trailing slash trimmed: the base of the request URLs in the Slack app's manifest (Event Subscriptions and Interactivity) and of a new GitHub App's webhook URL, such as `https://hooks.darkshift.io` for the home. A person's way back, OAuth redirects and sign-in callbacks, stays on the address they came to. Empty: the address each request came to. Rendered only when set |
| `api.clientAddressHeader` | `""` | The header that carries a caller's address, which the password sign-in's limits count failures by (`INFRARED_CLIENT_ADDRESS_HEADER`), such as `CF-Connecting-IP` where every request from outside comes through Cloudflare; empty: the first `X-Forwarded-For` address. Rendered only when set |
| `api.clientAddressProof.enabled` | `false` | The edge's proof (`INFRARED_EDGE_PROOF_SECRET`, the Secret `<fullname>-edge-proof`, on the API and the operator alone; workspace TODO 473, F4): the client-address header counts only on a request that carries the value the edge stamps. Needs `api.clientAddressHeader`; turn it off before the edge, and rotate by replacing the Secret's value in place, never by deleting it. Rendered only when true |
| `api.directory.serviceAccount` | `""` | The Google service account the API impersonates to read Workspace groups (`INFRARED_DIRECTORY_SERVICE_ACCOUNT`), `<name>@<project>.iam.gserviceaccount.com`, holding the Workspace role Groups Reader; empty: the directory is off, and no group gives a role. Rendered only when set. See "Sign-in, roles and git connectors" |
| `api.directory.api` | `admin` | `admin`, the Admin SDK Directory API, which tells a suspended person (who then holds nothing) and needs `admin.googleapis.com` in the account's project; or `cloud-identity` (`INFRARED_DIRECTORY_API`) |
| `api.directory.interval` / `.maxAge` | `2m` / `10m` | How often the groups are read, and how long a group's last good read gives roles (`INFRARED_DIRECTORY_INTERVAL`, `INFRARED_DIRECTORY_MAX_AGE`), Go durations; each empty one is left to the API, which has the same defaults |
| `api.defaultMonthlyBudgetUSD` | `"100.00"` | The monthly agent budget, in US dollars with at most two decimals, that the API gives each org it makes (`INFRARED_DEFAULT_MONTHLY_BUDGET_USD`, on the API alone; infrared-docs-internal ADR 0107). The operator holds an org's agent steps once its runs this calendar month (UTC) have spent its budget, and while it has none; an org admin or a platform admin changes it afterwards (`Organization.spec.monthlyBudget`). The API refuses to start on an amount it cannot read. Empty renders nothing and the API's own 100.00 holds. No rollout flag |
| `api.slotGoogleGroups` | `[]` | The Workspace groups, at most five lower-case addresses, whose active people the extension slot passes when they signed in with Google and linked no GitHub login (`INFRARED_SLOT_GOOGLE_GROUPS`, comma-joined, on the API alone; infrared-docs-internal ADR 0042, A13): while the API's rollout flag `slotGoogleIdentity` is on (`api.flags.slotGoogleIdentity: true`; the chart has no value of its own for a flag), its check answers such a person with `X-Infrared-User`, which each extension location sends on in place of `X-Infrared-Github`, and the extension's own list decides who gets in. The directory (`api.directory`) reads each group, mapped by a team or not; with it off nobody is in a group. Empty, or the flag off: such a person gets 401, as before. Rendered only when set. Set it only once the release that carries this value is Synced: an older chart's schema refuses the key |
| `api.agentGroups` | `[]` | The Workspace groups, at most five lower-case addresses, whose people are agents, workstation identities with Google accounts of their own (`INFRARED_AGENT_GROUPS`, comma-joined, on the API alone; workspace TODO 1200): while the API's rollout flag `agentAccess` is on (`api.flags.agentAccess: true`; the chart has no value of its own for a flag), a person of one holds the agent grant an org's access group of role `agent` gives it, and nothing else: no role and no platform admin, by any group, address, login or domain. An agent reports its workstation and its sessions, and mints its own tokens of kind org; every other operation, a tool's sign-in and the router's sign-in refuse it. The directory (`api.directory`) reads each group, mapped by a team or not; with it off (`api.directory.serviceAccount` empty) the chart refuses the value, as the API refuses to start, since no read of the groups could work. Empty, or the flag off: nobody is an agent, as before. Rendered only when set. Set it only once the release that carries this value is Synced: an older chart's schema refuses the key |
| `api.requestFiles.orgQuota` | `10Gi` | What an org's request files may take in all, a Kubernetes quantity (`INFRARED_REQUEST_FILES_ORG_QUOTA`, on the API alone; infrared-docs-internal ADR 0103): files a person attaches to a request, while the API's rollout flag `requestFiles` is on, kept in the media store; an upload past it is refused with what is used |
| `api.requestFiles.keepDays` | `30` | Days a request's files are kept once its Change ends (`INFRARED_REQUEST_FILES_KEEP_DAYS`, on the API alone; ADR 0103) |
| `api.strategy` | `{type: RollingUpdate, rollingUpdate: {maxSurge: 1, maxUnavailable: 0}}` | How a new API rolls out, the Deployment's strategy. The default starts the new pod beside the old one and stops the old one once the new one is ready, so it needs a node with room for a second API: the running pod's own node while the media volume is mounted, any node without it (`summaryvideo.storage.mount`). On a shape without that room, such as a hosted control plane's three `e2-highmem-2`, set `{type: Recreate}`: the old pod stops first (a short outage at each upgrade), and no `rollingUpdate` block is rendered beside it (since 0.1.0-alpha.213) |
| `api.flags` | `{}` | Flags (infrared-docs-internal ADR 0058): install-class behaviour declared in infrared-api, with its default in code, read through `GET /v1/flags`. Each key is a flag's camelCase name with no dots, such as `signInNotice`, and each value a string, a bool or an int; the schema refuses a dotted key, a map, a list and a fraction. They render the ConfigMap `infrared-flags` in the release namespace, always (no data when none is set), each value written as a string; the API reads it by name every 15 seconds, and it is mounted nowhere, so a change rolls nothing. A key no flag declares is reported by the API, never fatal. A self-hosted install may set any flag; a flag never opens anything the licence withholds. See "Upgrading" |
| `oidc.enabled` | `false` | Infrared as the OpenID Connect provider of the install's own tools, Grafana, Argo CD and Gitea (`INFRARED_OIDC`, api and operator; infrared-docs-internal ADR 0053), at the Installation's sign-in URL with `/api/v1/oidc`. With `oidc.grafanaURL` the gitops template signs people in to Grafana through it, and with `oidc.argocdURL` to Argo CD; with `gitea.browserURL` and `installation.previews.signInURL` this chart signs them in to Gitea. See "Signing in to the install's tools through Infrared" |
| `oidc.grafanaURL` | `""` | Grafana's address in a browser, `https://` (plain `http://` only for localhost), such as `https://grafana.example.com` (`INFRARED_OIDC_GRAFANA_URL`, api and operator, a trailing slash trimmed). Grafana's redirect URI is `<grafanaURL>/login/generic_oauth`; empty: no Grafana client |
| `oidc.argocdURL` | `""` | Argo CD's address in a browser, `https://` (plain `http://` only for localhost), such as `https://argocd.example.com` (`INFRARED_OIDC_ARGOCD_URL`, api and operator, a trailing slash trimmed). It is `argocd-cm`'s `url`, and Argo CD's redirect URI is `<argocdURL>/auth/callback`; empty: no Argo CD client |
| `oidc.giteaAdminGroup` | `platform-admin` | Gitea's admin group: the value of Infrared's claim `groups` that makes a person a Gitea site admin at each sign-in, and its absence no longer one (the key `ADMIN_GROUP` of `infrared-gitea-sign-in`, the source's `--admin-group`). `platform-admin` or `<org>:<role>` with a role of `org-admin`, `member` or `viewer`, as the claim holds them; anything else fails the render, since a misspelled group would take every site admin's flag away. Empty: Gitea changes nobody's admin flag at sign-in. Gitea reads it at its next start. See "Signing in to the install's tools through Infrared" |
| `oidc.mcpURL` | `""` | Where MCP clients on people's machines (Claude Code, `ir` for localred) reach the code index's tools, signed in through Infrared: the UI's address followed by `/mcp/code`, such as `https://infrared.example.com/mcp/code`, `https://` (plain `http://` only for localhost), a trailing slash trimmed. Set, the API has the public client `mcp` (`INFRARED_OIDC_MCP_URL`); with `oidc.enabled`, infrared-mcp serves the code tools and `knowledge_sources` there, for the platform org alone, to the provider's access tokens for this address (`INFRARED_MCP_CODE_URL`). Empty: the code tools stay inside the cluster |
| `installation.edge` | `""` | `traefik` or `gateway`; empty means traefik. The operator writes it to the Installation's `spec.edge` while that is empty (`INFRARED_EDGE`). See "The Installation's edge and previews" |
| `installation.previews` | `{}` | `domain` and `signInURL` (both required when set), optional `ingressHost`, `ingressIP`, `managedRoots`, `cloudflareTokenSecret` and `cloudflareTokenKey` (the managed roots' token; empty key is `api-token`), `customHostnames` and `acmeEmail` (a Gateway edge serves addresses under orgs' own domains as Cloudflare for SaaS custom hostnames, with Let's Encrypt's contact), and `domainTokenKey`: the key of `infrared-platform-tokens` with a Cloudflare token for `domain`'s zone alone, `cloudflare-domain-api-token`, and `signInPrivate` (off by default): Infrared's own name kept off a Gateway edge, served by the install's own private ingress (infrared-docs-internal ADR 0090; see "The Installation's edge and previews"). The operator writes it to the Installation's `spec.previews` while that is empty (`INFRARED_PREVIEWS`, JSON) |
| `installation.tunnel` | `{}` | The Cloudflare Tunnel a Gateway edge is reached through (infrared-docs-internal ADR 0064): `id`, its UUID in lower case (required when set), `credentialsKey`, the key of `infrared-platform-tokens` with its credentials file, empty for `cloudflare-tunnel-credentials`, `mode`, `only` (the default, the tunnel alone) or `beside` (cloudflared beside the edge on the nodes' own ports, ADR 0090), `publish` (with `beside` alone, off by default: external-dns points the edge's names at the tunnel), and `hostnames` (empty by default, at most 100 lower-case DNS names with no wildcard: the other names a record sends to the tunnel, each with a listener of its own on the edge, which cloudflared routes one by one, by that name, answering 404 for a name listed nowhere; ADR 0090). The operator writes it to the Installation's `spec.tunnel` while that is empty (`INFRARED_TUNNEL`, JSON). Empty: the edge on the nodes' own ports. See "The Installation's edge and previews" |
| `installation.privateEdge` | `false` | Keep a Gateway edge inside the cluster alone (`INFRARED_PRIVATE_EDGE`, operator, rendered only when true; infrared-docs-internal ADR 0100 D2): no Cloudflare Tunnel, no public name, no DNS record and so no Cloudflare credential, for an install nothing outside its cluster may reach, such as install conformance's throwaway one. The gitops template (`v0.1.44` on) renders the edge as behind a tunnel without cloudflared, and a person reaches a name by a port-forward. Written to the Installation's `spec.privateEdge` while that is off. Needs `installation.edge: gateway`; the render fails beside `installation.tunnel`, `installation.previews.customHostnames` or a Cloudflare credential (`platformTokens.cloudflareApiToken`, `.cloudflareDomainApiToken`, `.cloudflareTunnelCredentials`). See "The Installation's edge and previews" |
| `edge.workloadClusters` | `false` | Give each workload cluster marked for it an edge of its own (`INFRARED_EDGE_WORKLOAD_CLUSTERS`, operator, rendered only when true; infrared-docs-internal ADR 0104 D2): a workload Cluster labelled `infrared.darkshift.io/edge=tunnel` with its Cloudflare Tunnel's UUID in the annotation `infrared.darkshift.io/tunnel-id` gets Envoy Gateway, a Gateway for `*.<previews domain>`, cloudflared and edge-auth from the gitops template, and the operator copies the key `cloudflare-tunnel-credentials-<cluster>` of `infrared-platform-tokens` to it as `envoy-gateway-system/cloudflared-credentials`. Each zone on that cluster answers at its name under the previews domain; its other addresses, its ports and umbrella components stay on the management cluster's edge. Only on a Gateway edge with a previews domain and Infrared's own host, not the private edge. Off: a zone on a workload cluster has no address |
| `edge.checkedVisits` | `false` | A zone behind sign-in answers only a visit the sign-in check let in (`INFRARED_EDGE_CHECKED_VISITS`, operator, rendered only when true). In the generic chart Infrared writes for a zone on a Gateway edge, the check's 200 puts `X-Infrared-Checked` on the visit; the zone's route sends a visit with that header to the app, without it, and answers any other with 503 (the Service `<release>-unchecked`: the app's pods at a port none of them listens on). The operator rewrites each such chart that is still as Infrared wrote it, when this is turned on and when it is turned off again; one a team has edited it leaves alone, and its log names it. A public zone is as before. Turn it on once the install runs an infrared-api whose check sends the header and gitops template `v0.1.78`, whose edges drop a visitor's own copy of it: without the API's header a signed-in visitor gets the 503 too. Off: a zone's route leaves the check to the edge alone |
| `edge.visitorLimit` | `{mode: "", infrared: 600, zones: 1200, spare: []}` | How often one visitor may ask at a Gateway edge that is not private (`INFRARED_EDGE_VISITOR_LIMIT`, operator, rendered only with a mode; gitops template `v0.1.83`). A visitor is the address in `api.clientAddressHeader`, which the render fails without; a request without that header, one from inside the cluster or over a VPN, is not counted. `mode` `refuse` answers 429 past a figure, before the edge asks the sign-in check; `count` refuses nobody, and Envoy's metric `envoy_http_local_rate_limit_shadow_mode` counts what would have been. `infrared` is the requests a minute one visitor may make to Infrared's own name, `zones` to one site, that is to one route of any other name, on the management cluster's edge and on each workload cluster's own; each Envoy counts by itself, and everything counts, files and API calls too. `spare` lists the addresses and IPv4 ranges that are never counted. Empty mode: no limit, as before |
| `installation.telemetry` | `{url: "", platform: ""}` | A seed for the Installation's `spec.observability.telemetry` (infrared-docs-internal ADR 0044; ADR 0069 T5): the telemetry plane this install writes its numbers to and the platform label its series carry. The Installation is the source of truth, written by `ir install`'s registration (`install-<id>`), `ir local telemetry connect` (`<login>-<stack>`), `ir telemetry connect` and Settings, Telemetry, with the token in the Secret `monitoring/telemetry-token`; the operator copies these values in (`INFRARED_TELEMETRY_URL`, `INFRARED_TELEMETRY_PLATFORM`) only while that field is empty. The gitops template then renders the write: the metrics stack's own vmagent with the stack on, the telemetry component without it. Empty, and nothing connected: no write |
| `cloud` | `""` | The control plane's cloud, `gcp` or `aws` (empty is `gcp`): the default image registry and chart repository, Artifact Registry or ECR (ADR 0033) |
| `gitops.chartRepository` | `""` | This chart's OCI repository; empty for the cloud's (Artifact Registry's `.../infrared/charts`, or ECR's `<ecr>/charts` with `cloud: aws`), no `oci://` (`INFRARED_CHART_REPO`): the gitops repo's `infrared` Application pulls the chart from it, and the operator registers it with Argo CD with the pull secret's credential for its registry |
| `gitops.templateVersion` | `v0.1.47` (a workload cluster's own edge, ADR 0104 D2, on `v0.1.46`'s alert routing and `v0.1.44`'s private edge; an operator from infrared-operator `api/v0.158.0` on renders it) | infrared-gitops-template tag, or a full 40-character commit SHA, the API asks the operator to render (`INFRARED_GITOPS_TEMPLATE_VERSION`); new gitops repos take it, an existing one keeps its `spec.template.version` until that is patched. The Chart.yaml annotation `infrared.darkshift.io/gitops-template` equals it |
| `builds.registry` | `""` | Registry prefix kpack builds product images into (`INFRARED_BUILD_REGISTRY`); empty leaves the template's builds component out |
| `builds.placement` | `{nodeSelector: {}, tolerations: [], resources: {}}` | Where every Product's kpack builds run (`INFRARED_BUILD_PLACEMENT`, operator, as JSON): the node selector, tolerations and resources the operator writes into each kpack Image's `spec.build`, and `runtimeClassName` (e.g. `gvisor` for GKE Sandbox, ADR 0066 D5), which kpack copies to each build's pod; left out, builds run as before. The Jobs that fill the steps' Go build caches (`runner.goCache`) go there too |
| `registry.address` | `""` | The install's own registry, host and port with no scheme (`INFRARED_REGISTRY`, operator and API). See "The install's own registry" |
| `registry.retention.untaggedAfter` / `.keepTags` / `.keepNewest` / `.gcInterval` / `.gcDelay` | `""` / `[]` / `0` / `""` / `""` | Zot's retention and garbage collection (`INFRARED_REGISTRY_RETENTION`, operator, JSON); each empty one keeps the gitops template's: `24h`, `["^v[0-9]"]`, `10`, `1h`, `1h`. See "Backups" |
| `registry.buildCacheLimit` | `""` | How large a Product's build cache may grow in the install's registry, in `Mi` or `Gi`, such as `2Gi` (`INFRARED_BUILD_CACHE_LIMIT`, operator, rendered only when set): once an hour the operator deletes a larger one, and the next build makes a new one. Needs `registry.address`. Empty: no limit. See "The install's own registry" |
| `backup.recipients` | `[]` | age recipients (`age1...`, public keys) each backup is encrypted to; empty makes no backup. Seeds `spec.backup` (`INFRARED_COPIES`). See "Backups" |
| `backup.prefix` | `""` | The path everything is kept under in the backup bucket, with the bucket only; empty: `managementCluster.name` (`INFRARED_BACKUP`). See "Backups" |
| `backup.schedule` / `.mirror.schedule` | `""` / `""` | A backup, by the operator's CronJob `infrared-backup`, and the buckets' mirror to the backup bucket: five cron fields, UTC; empty: `5 * * * *`, `17 * * * *` (`INFRARED_COPIES`) |
| `backup.retention` | `""` | How long each backup, and what the mirror replaced or deleted, is kept, whole days; empty: `7d` (`INFRARED_COPIES`) |
| `backup.postgres.archive` | `false` | Barman's WAL archive of the platform's Postgres in the backup bucket, besides the dump in each backup (`INFRARED_COPIES`) |
| `restore.enabled` / `.from` / `.point` | `false` / `""` / `""` | Restore this install from the backup bucket at install (`INFRARED_RESTORE`, operator and API): the backup `point` names by its stamp, or the newest complete one at or before `from` (RFC 3339, UTC), or the newest when both are empty; never both. See "Restore at install" |
| `restore.postgresImage` | the gitops template's Postgres image, `ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie@sha256:...` | The restore Job's Postgres sidecar, which restores each consumer database's dump with `pg_restore`: the image the template's Postgres Cluster runs, `name:tag@sha256:digest`, so `pg_restore` and the server share a major; change the two together. See "Restore at install" |
| `conformance.installs.enabled` | `false` | Install conformance (`INFRARED_CONFORMANCE_INSTALLS`, operator, rendered only when true; infrared-docs-internal ADR 0100): the operator starts the runs of the ConformanceSuites with `spec.install`, each of which builds a cluster, installs Infrared there with `ir`, backs it up, loses the cluster, restores onto a second one and checks the same install came back, driven by a drill Job on this cluster. Each run spends: two clusters in turn, about $1.25 to $2. Off: an install suite schedules nothing and says why, and a run started by hand is Refused, nothing built. Needs `cli.image`'s tag or digest and the tools image: the render fails without them. Template conformance never reads it. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `conformance.drill.toolsImage` | `docker.io/alpine/k8s:1.37.4@sha256:cab28545…` | The image the drill's init container copies `kubectl` and `helm` from (`INFRARED_CONFORMANCE_DRILL_TOOLS_IMAGE`, operator, with `conformance.installs.enabled`), by digest: `registryToken.image`'s, which `scripts/verify.sh` holds equal |
| `cli.image.repository` / `.tag` / `.digest` | `infrared-cli` / `""` / `""` | The platform's own `ir` (darkshiftio/infrared-cli): its image, a build of `cmd/ir` whose entrypoint is `ir`, which install conformance's drill runs. With `conformance.installs.enabled` it is `INFRARED_CONFORMANCE_DRILL_IMAGE` on the operator, rendered as the components' images are, `<image.registry>/<repository>:<tag>@<digest>` (a tag left empty beside a digest is the chart's appVersion), and each install run's drill Job runs it as `ir drill`; nothing else renders it. No tag or digest here: the platform release pins both, `infrared-core.cli.image.tag` and `.digest` in the umbrella chart's values, the image of the release under test (ADR 0100, item 1.9). With `conformance.installs.enabled` and neither, the render fails. `conformance.drill.image`, where `0.1.0-alpha.290` kept it, is refused |
| `stores.enabled` | `false` | The gitops template installs the platform's stores, one Postgres and one object store (`INFRARED_STORES`, operator). With them the API gets the S3 identity `storage-reader`'s key from the Secret `infrared-storage-reader-s3`, optional, which the gitops template copies into the release namespace: Usage, Storage counts each org's files and lists a bucket by S3 with it where the filer refuses the API. See "The stores, the backup bucket and the components left out" |
| `stores.singleNode` | `false` | With `stores.enabled`, the object store runs on the cluster's one node, one SeaweedFS server of each kind and every file written once (`INFRARED_STORES_SINGLE_NODE`, operator), as a local install on one machine needs; off, it spreads over three nodes. The install's setting, never derived from the nodes; the gitops template's `infrared` Application carries it |
| `stores.objectStore.provider` | `""` | Where the stores' objects are. Empty: SeaweedFS in the cluster, as before. `gcs`: two buckets on Google Cloud Storage, which the install's owner makes, reached by Workload Identity with no key (`INFRARED_OBJECT_STORE_PROVIDER`, operator and API): the gitops template then installs no SeaweedFS, no Postgres of the platform's and no Agent Substrate, and the API has no media volume. Needs `stores.enabled` and both buckets; the render fails without them, with `summaryvideo.store` `both`, and with `backup.postgres.archive`, `stores.orgLayout`, `stores.policies` or `runner.actors`, which need what is left out (`edgeNodes.registry` needs the org layout, so it is not offered here either). Grant on each bucket: to `registry/zot` read and write on the registry's; to the API's ServiceAccount (`infrared-api` in the release namespace) list and read on the registry's and read and write on the media one. For a new install: nothing moves the objects of an install that runs SeaweedFS |
| `stores.objectStore.buckets.registry` | `""` | The bucket Zot keeps images in, under `zot/` (`INFRARED_OBJECT_STORE_BUCKET_REGISTRY`, operator; `INFRARED_REGISTRY_BUCKET`, API) |
| `stores.objectStore.buckets.media` | `""` | The bucket the API keeps videos and pictures in (`INFRARED_OBJECT_STORE_BUCKET_MEDIA`, operator; `INFRARED_MEDIA_BUCKET`, API) |
| `stores.orgLayout.enabled` | `false` | One path per org and kind in every store, `<store>/<org>/<kind>/<name>` (infrared-docs-internal ADR 0087; `INFRARED_STORES_ORG_LAYOUT`, operator): the registry's repositories become `<org>/images/...`, `<org>/charts/...` and `<org>/artifacts/...`, moved in a window with Zot stopped, each copy verified before its original is deleted; off again moves them back the same way. Rendered only with `stores.enabled`. Off in every 0.1 release |
| `stores.policies.enabled` | `false` | Storage policies per kind, for every org or one, applied by Zot's retention and SeaweedFS's path rules, and an org's files deleted with it (ADR 0087; `INFRARED_STORES_POLICIES`, operator). Needs `stores.orgLayout.enabled`: the render fails without it. Rendered only with `stores.enabled`. Off in every 0.1 release |
| `security.evidence.enabled` | `false` | Security evidence for customer releases (`INFRARED_SECURITY_EVIDENCE`, operator; infrared-docs-internal ADR 0088, infrared-operator#123): each org's cosign signing key in `ir-org-<org>/security-evidence-signing`, the org's evidence kept in the registry for its retention, and a Job on each image a customer release ships that runs Syft, Grype and cosign and publishes signed evidence to `<org>/evidence/releases`. Turn it on with the rollout flag `securityEvidence`, only where the CRDs are `0.1.0-alpha.253` or later. Off, none of it runs |
| `security.evidence.images.syft`, `.grype`, `.cosign` | `""` | The producers' images, each pinned by digest and the tool's shell variant (Syft's and Grype's `-debug`, cosign's `-dev`); empty keeps the operator's pin (`INFRARED_SYFT_IMAGE`, `INFRARED_GRYPE_IMAGE`, `INFRARED_COSIGN_IMAGE`). Handed on only with `enabled`; the schema refuses an image not pinned by digest |
| `security.evidence.scanMemory` | `""` | Grype's memory limit in every evidence Job, the producers' and the rescans' (`INFRARED_SECURITY_EVIDENCE_SCAN_MEMORY`, operator): a quantity of at least `1Gi`; empty keeps the operator's `4Gi`. Handed on only with `enabled` |
| `security.evidence.rescan.enabled` / `.hourUTC` / `.concurrency` | `false` / `8` / `2` | Daily rescans of what runs (`INFRARED_SECURITY_EVIDENCE_RESCAN`, operator and API; its hour and concurrency, operator; infrared-docs-internal ADR 0093 D7, D9): each day from `hourUTC` the operator scans each running image's stored SBOM again with the day's Grype database, at most `concurrency` at once, and the API opens an Incident for a finding the scan at ship did not count. Needs `enabled` |
| `security.evidence.platform.enabled` | `false` | The platform's own images get evidence (`INFRARED_SECURITY_EVIDENCE_PLATFORM`, operator and API; infrared-docs-internal ADR 0093 D1, D2, D9), signed with the install's platform org's key; the board draws it only with the rollout flag `postureInfrared`. Needs `enabled` |
| `security.evidence.retry.enabled` | `false` | Another attempt at an image whose evidence Job made no SBOM, or nothing at all (`INFRARED_SECURITY_EVIDENCE_RETRY`, operator; infrared-operator#212): at most four attempts in all, 30 minutes, 2 hours and 8 hours after each ended, once no other Release of the org recorded more of the image. Needs `enabled`. Off, such an image waits for the next Release of it |
| `security.evidence.grypeCopy.enabled` | `false` | Grype's vulnerability database from a copy in the install's registry (`INFRARED_SECURITY_EVIDENCE_GRYPE_COPY`, operator): the operator's leader copies Anchore's database each day from 07:30 UTC into the registry under `infrared/`, keeping two, and every evidence Job and rescan imports the newest copy, or downloads Anchore's when the copy is missing, more than 36 hours old or does not import. Needs `enabled` and the install's own registry. Off, every Job downloads Anchore's |
| `backup.bucket` / `.endpoint` / `.region` | `""` | The bucket outside the cluster the backups and the stores' mirror go to: its name, its S3 endpoint (`https://` and a host; `https://storage.googleapis.com` for Google Cloud Storage, reached keyless as the Jobs' ServiceAccounts) and the region requests are signed for (for Google Cloud Storage, the bucket's location). All three or none (`INFRARED_BACKUP`, operator, JSON) |
| `components.disabled` | `[]` | The gitops template's components the install leaves out, by name, e.g. `[infisical]` (`INFRARED_DISABLED_COMPONENTS`, operator, JSON) |
| `codeIndex.enabled` | `false` | Infrared's code index, which the gitops template runs in the namespace `code-index`: its image is handed to the operator among Infrared's own (`INFRARED_IMAGES`, `code-index`). Needs an `image.registry` other than the default, and a pin. See "The code index" |
| `codeIndex.knowledge.url` / `.ref` | `""` / `""` | The code index's record: the knowledge repository's URL (`https://` or `http://`) and the branch, tag or commit to read it at (empty: `main`). With `codeIndex.enabled`, written into `infrared-platform-tokens` at the install, and required wherever the chart renders that Secret. See "The code index" |
| `codeIndex.image.tag` / `.digest` | `v0.2.1-rc.228` / `sha256:3499a05c…` | The image `<image.registry>/infrared-codeindex`: a build of darkshiftio/infrared-codeindex `main` by the kaniko CronJob on infrared-cp-google (darkshiftio/gitops `components/infrared-builds`), tagged with the platform release it first ships in, and its `sha256:` digest |
| `cache.valkey.enabled` | `false` | Valkey, Infrared's API's shared cache (infrared-docs-internal ADR 0122), and the API pointed at it. On, the gitops template runs it in the namespace `infrared-cache`, at `valkey.infrared-cache.svc:6379`, which only infrared-api's pods reach, with no persistence and at most 256 MB of keys, the least recently used evicted first (`INFRARED_CACHE_VALKEY`, operator), and the API keeps what it verified there, each image's security evidence first, by what it is made of, for every replica at once (`INFRARED_CACHE_ADDRESS` and the values below, api; workspace TODO 1089); a Valkey that does not answer, or is not there yet, costs the API's reads nothing but the cache. Its password is made once in the cluster and copied into the release namespace as the Secret `infrared-valkey` (key `password`). Needs a gitops template with the component, and External Secrets. Set it in the install's values file: the template's `infrared` Application does not carry it. Off, nothing renders and each API replica caches in its own memory, as before |
| `cache.valkey.address` | `valkey.infrared-cache.svc:6379` | Valkey's host and port as the API reaches it, the template's Service, with no scheme (`INFRARED_CACHE_ADDRESS`, api) |
| `cache.valkey.username` | `""` | The Valkey user the API signs in as (`INFRARED_CACHE_USERNAME`, api). Empty: Valkey's default user, as the template's `requirepass` has it, and nothing rendered |
| `cache.valkey.passwordSecret.name` / `.key` | `infrared-valkey` / `password` | The Secret in the release namespace the template copies Valkey's password into, and its key: mounted optional at `/var/run/infrared/cache/password` (`INFRARED_CACHE_PASSWORD_FILE`, api), so the API starts before it is there, and read at each connection and every five minutes after, so a password put in place or rotated needs no restart. Empty name: nothing mounted, and no password sent |
| `substrate.testActors` | `false` | Agent Substrate's test actors, `counter-v1` and `sandbox-v1`, for the gitops template's counter test and fence check. Off, with `stores.enabled` and `registry.address`, adds `substrate-test-actors` to `INFRARED_DISABLED_COMPONENTS`. See "Substrate's test actors" |
| `edgeNodes.enabled` | `false` | Edge nodes (infrared-docs-internal ADR 0112; `INFRARED_EDGE_NODES`, operator, rendered only when true): the operator builds each EdgeNode as one Config Connector `ComputeInstance` in `edgeNodes.namespace`, an RKE2 VM from a base image it names exactly, and deletes it on `destroy` or with its EdgeNode. With it, `templates/operator/edge-nodes-rbac.yaml`: a ClusterRole on `edgenodes`, their status and their finalizers, and a Role in `edgeNodes.namespace` alone on `computeinstances.compute.cnrm.cloud.google.com`, with delete, and `get` on Secrets. Needs Config Connector serving there, and `project`, `subnetwork` and `serviceAccount`: the render fails without them. An operator image without the EdgeNode reconciler ignores it. Off: nothing of it is registered or rendered; destroy nodes first, since an EdgeNode that built one keeps its finalizer. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `edgeNodes.namespace` | `edge-nodes` | Config Connector's namespace for edge nodes (`INFRARED_EDGE_NODES_NAMESPACE`): each node's ComputeInstance `edge-node-<name>`, and its tailnet Secret `edge-node-<name>-tailnet`, key `authkey`. Config Connector's setup makes it; the chart never does |
| `edgeNodes.image` | `""` | The base image a node boots from when its EdgeNode names none (`INFRARED_EDGE_NODES_IMAGE`, rendered only when set), by its exact name in `project`, never its family, e.g. `edge-node-rke2-v1-37-3-rke2r1-20261214-1` |
| `edgeNodes.project` | `""` | The Google Cloud project nodes are built in and their images are read from (`INFRARED_EDGE_NODES_PROJECT`), where Config Connector's identity for edge nodes acts, e.g. `darkshift-preprod` |
| `edgeNodes.subnetwork` | `""` | The subnetwork a node's interface is on, with an ephemeral address (`INFRARED_EDGE_NODES_SUBNETWORK`): a name, taken in `project` and the node's region, e.g. `edge-nodes-us-central1`, or `projects/<project>/regions/<region>/subnetworks/<name>` |
| `edgeNodes.zones` | `[]` | The Compute Engine zones a node may be built in (`INFRARED_EDGE_NODES_ZONES`, comma-joined, rendered only when set; workspace TODO 1074), all in one region, the subnetwork's, e.g. `[us-central1-a, us-central1-b]`. The operator offers them on the Installation's status (`status.edgeNodes`), which infrared-api and the UI read, and refuses an EdgeNode in another zone; it holds no cloud credential to list a region's zones. Empty: any zone of the subnetwork's region |
| `edgeNodes.serviceAccount` | `""` | The Google service account a node runs as, which holds no role (`INFRARED_EDGE_NODES_SERVICE_ACCOUNT`), e.g. `edge-node@darkshift-preprod.iam.gserviceaccount.com` |
| `edgeNodes.tailnetLoginServer` | `""` | The tailnet's login server, Headscale's address (`INFRARED_EDGE_NODES_TAILNET_LOGIN_SERVER`, rendered only when set, a trailing slash trimmed), given to a node with its tailnet key. Empty: no node is given one |
| `edgeNodes.tailnetKeyCommand` | `""` | The command a platform admin runs on their own machine to mint a node's tailnet key (`INFRARED_EDGE_NODES_TAILNET_KEY_COMMAND`, rendered only when set; workspace TODO 1074): it prints one key, good once, for `tag:edge-node`, and nothing else. The operator never runs it: it offers it on the Installation's status, and infrared-api shows platform admins, for a node whose `apply` waits for its key, this command piped straight into the node's tailnet Secret, so the key is never printed. One line. Needs `tailnetLoginServer`. Empty: none is shown |
| `edgeNodes.registry` | `""` | The install's registry as nodes reach it (`INFRARED_EDGE_NODES_REGISTRY`, rendered only when set; workspace TODO 1044), a host with or without a port and no scheme or path, e.g. `registry.infrared-cp-google.private.darkshift.io`. Set, the operator gives each EdgeNode with action `apply` a registry user `<org>_edge_<node>`, which reads `edge/<org>/<node>/**` and `<org>/images/**` and writes nowhere; its login goes to the Secret `edge-node-<node>-registry` in the EdgeNode's own namespace and into the VM's metadata (`edge-registry`, `edge-registry-login`), and the VM is made once the registry takes it. The metadata also names `registry.address` (`edge-registry-mirror`), which the node mirrors to this host, so a manifest names an image as the cluster does. Set, the operator also makes the registry user `edge_publisher`, which reads, creates and updates under `edge/**` alone and deletes nothing: Infrared publishes what a node runs with it, and its login goes to the Secret `registry-edge-publisher` in the release namespace once the registry takes a push from it. Needs `registry.address`, `tenancy.registryPulls.enabled`, and `stores.enabled` with `stores.orgLayout.enabled`, which keeps an org's images at `<org>/images/`, where a node's login reads them: the render fails without them. Empty: no node is given a login, and `edge_publisher` and any login given before are retired. An operator image without it ignores it |
| `edgeNodes.gke` | `false` | Cluster targets (infrared-docs-internal ADR 0129, workspace TODO 1388; `INFRARED_EDGE_NODES_GKE`, operator, rendered only when true): an EdgeNode with `spec.target: cluster` is one GKE Standard cluster, which OpenTofu builds from infrared-iac-modules' template `gcp/gke-edge` through one of the org's own Verified Google cloud accounts (`spec.cloudAccount`), in that account's project, never `edgeNodes.project`. It pulls as a node's VM does: Infrared never connects to it, and it is built only once a platform admin has written the node's tailnet key and the registry has taken its login. A cluster costs its size's VM and $75.04 a month for GKE: $106.15 small, $132.61 medium, $186.53 large. Needs `enabled`, `registry`, `tailnetLoginServer`, `gkeTemplateVersion` and `gkeBundle`: the render fails without them. No right is added: the operator builds through the org's cloud account as for any org's Cluster. Off: every cluster target is refused (`TargetNotOffered`) and nothing is built for one, VMs as before; deleting a cluster target's EdgeNode still destroys what was built. An operator image without it ignores it |
| `edgeNodes.gkeTemplateVersion` | `""` | The tag of infrared-iac-modules, `vX.Y.Z`, whose template `gcp/gke-edge` builds a cluster target (`INFRARED_EDGE_NODES_GKE_TEMPLATE_VERSION`, with `gke` alone). A built cluster keeps the version it was built with |
| `edgeNodes.gkeBundle` | `""` | The platform's bootstrap every cluster target pulls through Config Sync (`INFRARED_EDGE_NODES_GKE_BUNDLE`, with `gke` alone), an OCI reference by digest, `<registry>/<path>[:tag]@sha256:<64 hex digits>` |
| `edgeNodes.gkeVariables` | `{}` | Inputs of `gcp/gke-edge` the install gives every cluster target beside the operator's own (`INFRARED_EDGE_NODES_GKE_VARIABLES`, one JSON object, with `gke` alone and rendered only when set): at most 16, each a string, e.g. `{release_channel: "STABLE"}`. The operator gives each target its own project's nodes' account (`node_service_account`, `edge-node@<project>`), so the install never names one. Never a secret: each value rests in every cluster target's Cluster. The operator stops at start on one of its own inputs here (`project_id`, `zone`, `name`, `size`, `labels` and the rest) |
| `addressBlocks.enabled` | `false` | Blocking an attacking address (infrared-docs-internal ADR 0133; `INFRARED_ADDRESS_BLOCKS`, operator and API, rendered only when true): the operator blocks each AddressBlock, one address or one small range, at Cloudflare on every site of one account, by one IP Access rule, with the rights of `templates/operator/address-blocks-rbac.yaml`, rendered only then too. Needs `cloudflare.accountID`: the render fails without it. Each rule's note names the install, `managementCluster.name`, and the operator changes and deletes the rules that name its own alone: two installs that block on one Cloudflare account need two names, or each removes the other's rules, and a copy restored beside its original keeps this off. Turned off, on another account or under another name of the install, the rules already written stay at Cloudflare for a person to remove: end every block first. What people see is infrared-api's rollout flag `addressBlocks` (`api.flags`). An operator image without the AddressBlock reconciler ignores it |
| `addressBlocks.cloudflare.accountID` | `""` | The id of the Cloudflare account whose rules block an address (`INFRARED_ADDRESS_BLOCKS_CLOUDFLARE_ACCOUNT`, operator and API), the one the install's sites are on: 32 digits and letters from a to f |
| `addressBlocks.cloudflare.tokenSecret` / `.tokenKey` | `infrared-platform-tokens` / `cloudflare-address-blocks-token` | The Secret in the release namespace, and its key, that hold the Cloudflare token (`INFRARED_ADDRESS_BLOCKS_TOKEN_SECRET`, `INFRARED_ADDRESS_BLOCKS_TOKEN_KEY`, operator alone), read at each use. A token of its own, never the DNS one, with one permission on the account, Account Firewall Access Rules Write. The install writes it there: no value of this chart holds it |
| `addressBlocks.neverBlock` | `[]` | What this install never blocks (`INFRARED_ADDRESS_BLOCKS_NEVER_BLOCK`, operator and API, one JSON list, rendered only when set), each an address or a range of any size and whose it is, e.g. `[{cidr: 198.51.100.0/24, name: the office}]`. An address or a range that overlaps one is refused, whichever holds the other, and one that is blocked already is unblocked. Private, reserved and documentation addresses and Cloudflare's own are refused everywhere. An entry's optional `kind` groups the list on the Blocked addresses page: `system` for a machine of the install's own, `team` for a network its people work from, `guest` for somebody invited to try its doors |
| `managedWorkstations.enabled` | `false` | Managed workstations (workspace TODO 1571; `INFRARED_MANAGED_WORKSTATIONS`, operator, rendered only when true): the operator makes, turns on and off, saves and moves each Workstation with `spec.managed`, at one of the install's WorkstationPlaces, a cluster of the platform's own that a person prepared for them, with the rights of `templates/operator/managed-workstations-rbac.yaml`, rendered only then too. What it may do on a place's cluster, that cluster says to whoever its Cluster's kubeconfig signs in. Turned off again, every workstation goes on as it is, and nobody saves, moves, starts or stops one |
| `billing.stripe.enabled` | `false` | Billing through Stripe, for an install that sells seats (infrared-docs-internal ADR 0118). On, the Secret `billing.stripe.secretName` (`infrared-billing-stripe`: keys `api-key`, a restricted key, and `webhook-secret`) is mounted into the API, required, at `/var/run/infrared/billing-stripe`, and the API is told what the install sells: the lookup keys of the provider's prices (`billing.stripe.prices.seat`, required, `.modelUsage`, `.product`, `.customDomain`, and the self-hosted licence's `.licensePlatform` and `.licenseSeat`, yearly, by default `license.business.platform_yearly_usd` and `license.business.seat_yearly_usd`; no amount is a value of this chart), `billing.stripe.enrollFrom` (required: when the plan began here; orgs made before it are grandfathered), `billing.stripe.trial` (`4h`), `.freeSeats`, `.seatCap` and `.exemptOrgs` (`INFRARED_BILLING_*`). The API charges nobody until its rollout flag `billing` is set in `api.flags`. A key that starts `sk_live_` or `rk_live_` is live; any other is a sandbox's. The Secret's `webhook-secret` is the normal case: with it Stripe's events keep every plan and licence up to date, beside one reconcile when the API starts, and the endpoint subscribes to the events in [Stripe's webhook endpoint](#stripes-webhook-endpoint). An install Stripe cannot reach, a localred stack on a laptop, leaves `webhook-secret` out and the API reconciles every 10 minutes instead (it logs `no webhook secret: polling every 10 minutes`). |
| `billing.stripe.automaticTax` | `true` | Ask Stripe Tax to compute the tax of every subscription and Checkout page the API makes (`INFRARED_BILLING_AUTOMATIC_TAX`; the owner, 2026-12-21). Both card pages collect the billing address, which Stripe Tax places a customer by. Stripe refuses automatic tax until Stripe Tax is set up on the account, a person's work in the dashboard (a head office address and the registrations): set `false` on an account where it is not, as the sandbox is on 2026-12-21. |
| `licenseShop.signingKey.existingSecret` | `""` | The licence shop (infrared-docs-internal ADR 0119, Buying a key): an existing Secret whose key `signing-key` holds the base64 of the Ed25519 private key (64 bytes) or seed (32 bytes) the install signs the self-hosted licences it sells with. Named, it is mounted read-only into the API at `/var/run/infrared/license-signing` (`INFRARED_LICENSE_SIGNING_KEY_FILE`), required. A sandbox Stripe key must come with a key of its own and a live one with the production key: the API refuses to start otherwise. Empty mounts nothing, and the shop answers 503. Nothing is sold until the API's rollout flag `licenseShop` is set in `api.flags`. The API keeps each sale as a `License` and its key in the Secret `license-<name>`. |
| `networkService.mode` | `""` | The network service (infrared-docs-internal ADR 0099; `INFRARED_NETWORK_SERVICE`, operator and API): `loadBalancer` or `nodePort`, how traffic reaches the entry of an org that turns the service on, for its zones' TCP and UDP ports. Empty: the install does not have it, and Settings offers it to nobody. Nothing is made until an org turns it on and a zone claims a port. Needs a Gateway edge |
| `tenancy.networkPolicies.enabled` | `false` | The network fence (infrared-docs-internal ADR 0066 D1; `INFRARED_NETWORK_POLICIES`, operator): every org's namespaces get the operator's NetworkPolicy, every platform namespace the gitops template's, and this chart's own namespace three (`templates/networkpolicy.yaml`): the API admits the UI, MCP, the operator, the summary video Jobs, the edge (Envoy, or Traefik), Alertmanager, Grafana and vmagent alone; every other pod admits the platform, every namespace that is neither an org's nor a zone, and Gitea and MCP the org's steps and builds; a zone snapshot reaches its zone, DNS and the internet alone. Needs a CNI that enforces NetworkPolicy. The gitops template's `infrared` Application carries it |
| `tenancy.registryPulls.enabled` | `false` | The registry by identity (infrared-docs-internal ADR 0066 D3; `INFRARED_REGISTRY_PULLS`, operator): the install's registry (`registry.address`) reads for no one without a login, every signed-in user reads `platform/` (kpack's builder), and each org's user alone its own path; the operator writes each zone of an org the Secret `zot-pull`, the org's own registry user, listed on the zone's `default` ServiceAccount. With `substrate.testActors`, anyone still reads `platform/substrate/` (atelet pulls with no login). Needs `registry.address`. The gitops template's `infrared` Application carries it |
| `tenancy.storesSecurity.enabled` | `false` | The stores' own security (ADR 0066 D3; `INFRARED_STORES_SECURITY`, operator, for the gitops template): SeaweedFS under mutual TLS from cert-manager and signed tokens, the master's HTTP API off; Zot, Agent Substrate and the backups keep speaking S3 with their identities. Needs `stores.enabled`. Over stores that already run, the object store refuses for a few minutes while its servers roll. The gitops template's `infrared` Application carries it |
| `tenancy.tenantPods.enabled` | `false` | Tenants' pods (infrared-docs-internal ADR 0066 D4, D5; `INFRARED_TENANT_PODS`, operator): each zone on this cluster of an org but the platform org carries, in its values file, what the install requires of its pods (no Kubernetes token, `tenancy.tenantPods.placement`), which the chart Infrared scaffolds applies from `.Values.tenancy` and a Product's own chart must apply too; each such zone's `default` ServiceAccount and each org's `builder` mount no token. Off, the operator takes the zones' block out. The gitops template's `infrared` Application carries it |
| `tenancy.tenantPods.placement` | `{}` | Where tenants' zone pods run: `nodeSelector`, `tolerations` and `runtimeClassName` (e.g. the tenants pool under GKE Sandbox's `gvisor`), as `builds.placement` but without resources |
| `tenancy.quotas.enabled` | `false` | Quotas (ADR 0066 D4; `INFRARED_TENANT_QUOTAS`, operator): the zones on this cluster of an org but the platform org share `tenancy.quotas.zones` evenly, each with the ResourceQuota `infrared-quota` (no LoadBalancer or NodePort Service) and the LimitRange `infrared-limits` (a container without resources gets the scaffolded chart's defaults; at most 2Gi of scratch disk); the org's builds namespace gets `tenancy.quotas.builds`. Off, the operator removes its own. The gitops template's `infrared` Application carries it |
| `tenancy.quotas.zones` | `{cpu: "2", memory: 4Gi, storage: 10Gi, pods: 20, volumes: 4}` | One org's zones on this cluster together: CPU and memory asked for (memory also their limit), disk across volumes, pods (each zone at least 2) and volumes (0 allows none) |
| `tenancy.quotas.builds` | `{concurrency: 2, memory: 4Gi}` | One org's builds: how many at once, and the most memory one build container may have (its default too) |
| `tenancy.admissionPolicies.enabled` | `false` | Admission policies (ADR 0066 D6; `INFRARED_ADMISSION_POLICIES`, operator): ValidatingAdmissionPolicies `infrared-tenancy-*` that refuse, in the namespaces of every org but the platform org, what anyone but Infrared's own ServiceAccounts makes that crosses the tenancy (LoadBalancer, NodePort and ExternalName Services, hand-written endpoints, a route on another zone's name, the platform's kinds, egress to the private ranges, pods off the tenants' placement or with a token, changes to what Infrared made), any namespace deleted by Argo CD, and any namespace Argo CD would make but a zone's under Pod Security restricted and a platform component's: the operator makes each org's zones itself (the security review of 2026-11-21, F31). Needs Kubernetes 1.31 or later, whose CEL takes the IP and CIDR libraries in new expressions. Off, the operator removes its own. The gitops template's `infrared` Application carries it |
| `tenancy.admissionPolicies.platformNamespaces` | `[]` | The install's own platform namespaces that Argo CD may make, beside the gitops template's and the chart's, which the operator knows (`INFRARED_ADMISSION_PLATFORM_NAMESPACES`, operator, JSON; rendered only with `enabled`). A platform Application of the install's own that relies on `CreateNamespace=true` for a namespace not there yet is refused until it is listed, e.g. `[private-access]` |
| `tenancy.denyLogging.enabled` | `false` | Deny logging (ADR 0066 D10; `INFRARED_DENY_LOGGING`, operator): GKE Dataplane V2 logs each connection a NetworkPolicy refuses in the namespaces of every org but the platform org (NetworkLogging `default` and each namespace's annotation); elsewhere nothing is logged. The gitops template's `infrared` Application carries it |
| `tenancy.argoCD.restrictDefaultProject` | `false` | Argo CD's default project (ADR 0066 D10; `INFRARED_ARGOCD_RESTRICT_DEFAULT_PROJECT`, operator): `default`, which the gitops template's root Applications use, takes the platform org's gitops repo and Argo CD's own objects in its namespace alone. Off, Argo CD's own `default` is put back if the operator restricted it. The gitops template's `infrared` Application carries it |
| `tenancy.argoCD.orgClusterMemory` | `""` | Argo CD's controllers and the clusters orgs own (`INFRARED_ARGOCD_ORG_CLUSTER_MEMORY`, operator): a whole number of Gi, such as `4Gi`, runs two application controllers with this memory limit each, one for this cluster and the platform's workload clusters, one for the clusters orgs own. Set it before any org has cluster self-service. Empty, one controller for every cluster and no limit, as Argo CD ships it. The gitops template's `argocd` and `infrared` Applications carry it |
| `tenancy.buildCaps.enabled` | `false` | Build caps (workspace TODO 473; `INFRARED_BUILD_CAPS`, operator): for every org but the platform org, each build pod gets `deadlineMinutes` as its `activeDeadlineSeconds`, so a build that runs past it fails, and the minutes the org's builds ran are added up per UTC day, each build once, in the ConfigMap `build-minutes-<org>` in this namespace, which the API's Usage page reads; at `minutesPerOrgPerDay` the ResourceQuota `infrared-build-pause` (no pods) holds the org's new build pods until midnight UTC, and a build already running finishes. Off, the operator removes its own. The gitops template's `infrared` Application carries it |
| `tenancy.buildCaps.deadlineMinutes` / `.minutesPerOrgPerDay` | `20` / `60` | Minutes one build may run (0 sets no deadline), and build minutes one org may use a UTC day (0 neither counts nor holds); not both 0 |
| `tenancy.tenantStorage.enabled` | `false` | Tenants' storage (workspace TODO 473; `INFRARED_TENANT_STORAGE`, operator): the volumes of every org but the platform org share `capGi`, and the ValidatingAdmissionPolicy `infrared-tenancy-storage` refuses a tenant's new or larger volume past what remains, counting each volume at least `minDiskGi`. Needs Kubernetes 1.30 or later. Off, the operator removes its policy. The gitops template's `infrared` Application carries it |
| `tenancy.tenantStorage.capGi` / `.minDiskGi` | `0` / `10` | GiB every tenant org's volumes may hold together (above 0 when enabled): the cloud's disk quota, less the nodes' disks at the node pools' most and the platform's own volumes; and the smallest volume the cloud makes (10 GiB for GKE's balanced persistent disk) |
| `image.registry` | `""` | Registry prefix for every component; empty for the cloud's default (see `cloud`). During the 0.1 track the chart pins the preprod kpack builds by digest (`<c>.image.tag: main`, `<c>.image.digest`). Any other registry is handed to the operator with every pin (`INFRARED_IMAGE_REGISTRY`, `INFRARED_IMAGES`) for the gitops template |
| `image.pullPolicy` | `IfNotPresent` | Pull policy for every component |
| `imagePullSecrets` | `[]` | `[{name: ...}]` on every pod; the first is `INFRARED_IMAGE_PULL_SECRET`, which the operator also copies into each org namespace and sets on every runner Job. With `registryToken`, empty: `INFRARED_IMAGE_PULL_SECRET` is `registry-token` |
| `imageCredentials.registry` / `.username` / `.password` | `ghcr.io` / `""` / `""` | With a username and password, the chart renders the Secret named by `imagePullSecrets[0]` (see "Secrets from values"). Pass the password with `--set-file` |
| `registryToken.gcpServiceAccount` | `""` | A Google service account whose access token the chart writes to the Secret `registry-token` every 30 minutes, the install's pull secret, through Workload Identity (see "The registry token"); empty for none |
| `registryToken.aws.region` / `.roleArn` / `.hostNetwork` | `""` / `""` / `false` | ECR's token instead, written the same way: the region, an IRSA role on EKS (empty: the node's role), and the host's network for EC2 nodes whose metadata answers one hop. See "On AWS: ECR's token" |
| `registryToken.registry` | `""` | The registry host the token is for; empty for `image.registry`'s host |
| `registryToken.image` | `docker.io/alpine/k8s:1.37.4@sha256:cab28545…` | The token Job's image: curl, jq, kubectl and the AWS CLI, by digest |
| `platformTokens.cloudflareApiToken` / `.existingSecret` | `""` | Token rendered into Secret `infrared-platform-tokens`, key `cloudflare-api-token`; or `infrared-platform-tokens` when it already exists. Pass the token with `--set-file` |
| `platformTokens.cloudflareDomainApiToken` | `""` | A Cloudflare token for the zone of `installation.previews.domain` alone, when that zone is not the one of Infrared's own name (a hosted plane's tenants' domain, infrared-docs-internal ADR 0063), rendered into `infrared-platform-tokens`, key `cloudflare-domain-api-token`, and named by `installation.previews.domainTokenKey`; absent when empty. Pass it with `--set-file` |
| `platformTokens.cloudflareTunnelCredentials` | `""` | A Cloudflare Tunnel's credentials file, for `installation.tunnel` (ADR 0064), rendered into `infrared-platform-tokens`, key `cloudflare-tunnel-credentials`, which the gitops template copies to cloudflared; absent when empty. JSON: one trailing newline is trimmed, nothing else, and the chart refuses a file that is no JSON object with a `TunnelID`, or another tunnel's than `installation.tunnel.id`. Pass it with `--set-file` |
| `platformTokens.backupAccessKeyId` / `.backupSecretAccessKey` | `""` | The backup bucket's key, both or neither, rendered into `infrared-platform-tokens`, keys `backup-access-key-id` and `backup-secret-access-key`; refused with Google Cloud Storage, which takes none. Pass them with `--set-file` |
| `platformTokens.codeIndexGithubAppId` / `.codeIndexGithubAppInstallationId` / `.codeIndexGithubAppPrivateKey` | `""` | The code index's GitHub App, all three or none and only with `codeIndex.enabled`: its ID and its installation's (numbers) and its private key (PEM), rendered into `infrared-platform-tokens`, keys `code-index-github-app-id`, `-installation-id` and `-private-key`; empty for none. Pass them with `--set-file` |
| `platformTokens.googleClientId` / `.googleClientSecret` | `""` | Sign in with Google's OAuth client (a Web application client), both or neither, rendered into `infrared-platform-tokens`, keys `google-client-id` and `google-client-secret`; the API reads them at use, so a client patched into the Secret later needs no restart. Its redirect URIs are `<address>/api/v1/auth/google/callback` for every address people open Infrared at. Which Google Workspace domains may sign in is a setting in Infrared (Settings, Sign-in). Pass the secret with `--set-file` |
| `platformTokens.alertsSlackWebhook` | `""` | Slack's incoming webhook for the install's own alerts (workspace TODO 1117), `https://hooks.slack.com/services/...`, rendered into `infrared-platform-tokens`, key `alerts-slack-webhook`, for `observability.alerts.slack.enabled`: the gitops template copies it into `monitoring`, where Alertmanager reads it. Anyone who holds it can post to its channel: pass it with `--set-file`, never in a values file. Whitespace around it is trimmed; the render refuses anything else and never prints it. With `existingSecret`, a person adds the key to that Secret |
| `gitea.enabled` | `false` | Run Gitea, the chart's gitea dependency, and hand its address to the operator and the API (`INFRARED_GITEA_URL`) and its admin Secret to the API (`INFRARED_GITEA_ADMIN_SECRET`). See "Gitea" |
| `gitea.browserURL` | `""` | The address browsers open that Gitea at, `https://` (plain `http://` only for localhost), with `gitea.enabled` only (`INFRARED_GITEA_BROWSER_URL`, api). Gitea's `ROOT_URL` follows it, with a trailing slash; empty keeps `ROOT_URL` the Service address. Set, Infrared may register its own Gitea connector there, and with `oidc.enabled` and `installation.previews.signInURL` Gitea signs people in through Infrared; empty keeps both off. See "Gitea" |
| `gitea.events.enabled` | `false` | Gitea's events reach the API, with `gitea.enabled` only (the render fails without it): the API's events listener (`INFRARED_EVENTS_ADDR` `:18091`, container and Service port `events`), with the network fence a rule admitting Gitea's pods to TCP 18091 alone, the operator's `INFRARED_GITEA_EVENTS_URL` (the API's Service on 18091), where each org's bot keeps a hook on its Gitea organization, and Gitea's `[security] ALLOWED_HOST_LIST = private:18091` and `[webhook] DELIVER_TIMEOUT = 15`. Off, Gitea keeps its defaults (empty and 5). The API acts on them only under its rollout flag `giteaEvents` (`api.flags`), and an org's issues and pull requests start runs only once an org admin turns them on. See "Gitea" |
| `gitea.persistence.storageClass` / `.size` | `""` / `10Gi` | StorageClass and size of Gitea's volume; empty uses the cluster's default class |
| `gitea.*` | one pod, SQLite, no Ingress or SSH | The gitea chart's own values, preset as "Gitea" describes. `gitea.fullnameOverride` (`gitea`) and `gitea.gitea.admin.existingSecret` (`infrared-gitea-admin`) are fixed |
| `giteaAdmin.existingSecret` | `""` | `infrared-gitea-admin` when it already exists, as under Argo CD; the chart then renders none |
| `setup.token` / `setup.existingSecret` | `""` | Setup token override / existing Secret (see above) |
| `session.key` / `session.existingSecret` | `""` | Session key override / existing Secret |
| `license.key` / `license.existingSecret` | `""` | The licence (`--set-file`), rendered into Secret `infrared-license` and kept; or an existing Secret with key `license`, handed to the API and the operator as `INFRARED_LICENSE_SECRET`. Not both |
| `mcp.token` / `mcp.existingSecret` | `""` | MCP token override / existing Secret |
| `mcp.access.token` / `mcp.access.existingSecret` | `""` | Bearer token MCP clients must send to `/mcp` / existing Secret |
| `mcp.sharedEndpoint.public` | `false` | Serve the shared-token `/mcp` on infrared-mcp's public listener, which the UI's `/mcp` route and so the install's public name reach (`INFRARED_MCP_PUBLIC_SHARED=on`, rendered only when true). False takes it off: `/mcp` there answers 404 (C33), while `/mcp/code` for people signed in (`oidc.mcpURL`) and the in-cluster code listener on 8081, which agent steps reach, stay. Reach the shared-token `/mcp` over a port-forward or the VPN. An infrared-mcp image from before C33 serves the public `/mcp` whatever this says |
| `observability.metricsURL` | `http://vmsingle-victoria-metrics-k8s-stack.monitoring.svc:8428` | Where the API reads SLO error ratios (`INFRARED_METRICS_URL`); empty reports every SLO as no-data |
| `observability.platformProduct` | `""` | The platform org's Product that the install's own Incidents open on (`INFRARED_PLATFORM_PRODUCT`, api; infrared-docs-internal ADR 0069 T9): the gitops template routes every alert of the install itself (the API, the operator, the store, the metrics' copy, the Kubernetes rules) to the API's platform receiver, `/v1/webhooks/alertmanager/_platform`, with the token of the Secret `monitoring/infrared-alert-webhook`, which the operator writes. The home's is `infrared-platform`. Empty: an install-wide Incident, on Settings' install-wide panels. Rendered only when set |
| `observability.metricsAuth.stage` | `off` | The metrics store and Alertmanager behind vmauth, the gitops template's door (infrared-docs-internal `docs/home-defense.md`, step 5); each stage includes the ones before it. `door`: the template makes vmauth and its users, and Grafana reads through it (`INFRARED_METRICS_AUTH` and `INFRARED_METRICS_TOKEN_AUDIENCE`, operator). `clients`: the API and the operator, and the operator's upgrade guard, read and write through the door at `url`, each with its own ServiceAccount token of `audience`, projected at `/var/run/secrets/infrared.darkshift.io/metrics/token` (`INFRARED_METRICS_URL`, `INFRARED_METRICS_TOKEN_FILE`, api and operator); `metricsWriteURL`, when set, is kept and gets the token too. `enforced`: the stores, the vmagents, vmalert, Alertmanager, kube-state-metrics and the VictoriaMetrics operator answer only the stack's own pods, the door and the Kubernetes API's proxy. A token is checked against the cluster's service account issuer, which must publish its keys (GKE, EKS; not k3s). Never carried into the template's `infrared` Application, so one values commit moves a stage either way |
| `observability.metricsAuth.url` | `http://vmauth-victoria-metrics-k8s-stack.monitoring.svc:8427` | The door's address, where the API and the operator read and write from `clients` on |
| `observability.metricsAuth.audience` | `infrared-metrics` | The audience of the API's and the operator's tokens, a DNS label, which the door's users match |
| `observability.nodeExporterAuth.enabled` | `false` | node-exporter behind kube-rbac-proxy (`INFRARED_NODE_EXPORTER_AUTH`, operator; the same step): it answers on each node's port 9100 over TLS, and only a token allowed to get its Service's subresource, which the template gives vmagent |
| `observability.alerts.slack.enabled` | `false` | Slack for the install's own alerts that ask for it (`INFRARED_ALERTS_SLACK`, operator, rendered only when true; workspace TODO 1117): the gitops template has Alertmanager send each alert labelled `infrared_slack`, today the copy of Grype's database's two, to a Slack incoming webhook too, as a message that says what is wrong, since when, what it costs and what to do, and again when it ends; the API's platform receiver gets them as before. The webhook is `infrared-platform-tokens`' key `alerts-slack-webhook` (`platformTokens.alertsSlackWebhook`, or by hand beside `existingSecret`), which the template copies into `monitoring`: add it first, since its copy reports an error until it exists. Never carried into the template's `infrared` Application, so a values commit turns it on and off |
| `telemetry.plane` | `https://telemetry.darkshift.io` | The telemetry plane this install registers with and writes to (`INFRARED_TELEMETRY_PLANE`, api; ADR 0069 T1 and T3), `https` with no path (plain `http` for localhost alone), a trailing slash trimmed: the home, infrared-cp-google, at the name of its own that answers the telemetry paths alone (workspace TODO 745), until groundcover's central ingestion takes over, when this value moves and no install changes. While the plane is this address, the API moves a write path its Installation names at the home's old public name, `infrared.internal.darkshift.io`, to the same path here at start; the token stays valid. Overridable per install; empty: the API's own default, the same address |
| `telemetry.publicURL` | `""` | On a plane of record, its public write address (`INFRARED_TELEMETRY_PUBLIC_URL`, api; workspace TODO 745), `https` with no path (plain `http` for localhost alone), a trailing slash trimmed: the base of every write path it hands out, to installs that register with it and to stacks it vouches for, so a stack connected over a private name still writes to one it can reach. The home sets `https://telemetry.darkshift.io`. Empty: this install takes no other install's registration (`POST /v1/telemetry/installs` answers 404), and a stack writes to the address its request came to. Rendered only when set |
| `telemetry.installsMax` | `1000` | On a plane, how many installs it registers (`INFRARED_TELEMETRY_INSTALLS_MAX`, api; security brief 2026-11-21, F11): past it, a new install's registration answers 503 with `Retry-After`, while a known install still rotates its token. About 450 bytes each in the Secret `infrared-telemetry-tokens`. `0`: not rendered, and the API's own default, the same 1000, applies. Needs an infrared-api with F11 (infrared-api #109); an older one ignores it |
| `supportChat.baseUrl` | `""` | The chat with the install's support desk (workspace TODO 668), behind infrared-api's rollout flag `supportChat` (`api.flags.supportChat`): the desk's address in a browser, where the page loads Chatwoot's website widget from (`INFRARED_SUPPORT_CHAT_BASE_URL`, api), `https` (plain `http` only for localhost), a trailing slash trimmed. The API answers `get-support-chat` with 404 until every `supportChat` value is set, the key's Secret holds the key and an org is listed |
| `supportChat.websiteToken` | `""` | The desk's website inbox's token (`INFRARED_SUPPORT_CHAT_WEBSITE_TOKEN`, api), public by design: every page that carries the widget holds it |
| `supportChat.install` | `""` | This install's name to the desk (`INFRARED_SUPPORT_CHAT_INSTALL`, api), a DNS label: `hosted` on Darkshift's hosted plane, `internal` on the home, a localred stack's name on one. Every identifier the API signs starts with it |
| `supportChat.orgs` | `[]` | The orgs that opted in to the chat, by name (`INFRARED_SUPPORT_CHAT_ORGS`, api, comma-separated): support is opt-in, so only a person who belongs to one gets it, by a team of the org that lists them, or as a platform admin, of the platform org. Empty: nobody does. A switch an org's own admins turn comes later |
| `supportChat.hmacKeySecret.name` / `.key` | `""` / `hmac-key` | An existing Secret in the release namespace, and its key, holding the desk's inbox's key, which the API signs each person's identifier with: mounted optional at `/var/run/infrared/support-chat/hmac-key` (`INFRARED_SUPPORT_CHAT_HMAC_KEY_FILE`, api), so an install without it still starts, and read at every call, so a key put in place or rotated later needs no restart. Empty name: nothing mounted |
| `runner.placement` | `{nodeSelector: {}, tolerations: [], resources: {}}` | Where agent steps' runner pods run (`INFRARED_AGENT_STEP_PLACEMENT`, operator, as JSON): a node selector, tolerations, the agent's container's resources, and `runtimeClassName` (e.g. `gvisor` for GKE Sandbox, ADR 0066 D5); left out, steps run as before |
| `runner.sandbox` | `{runtimeClassName: "", nodeSelector: {}, tolerations: []}` | Agent steps' runner Jobs in a sandbox (`INFRARED_RUNNER_SANDBOX`, operator, as JSON, rendered only when `runtimeClassName` is set): every runner Job's whole pod runs under that RuntimeClass, such as `gvisor` on a GKE Sandbox node pool, on the nodes `nodeSelector` and `tolerations` name in place of `runner.placement`'s, which still sizes the agent's container and places Agent Substrate's WorkerPool (`runner.actors`); left out, the RuntimeClass's own scheduling places the pods (GKE's `gvisor`: nodes labelled `sandbox.gke.io/runtime=gvisor`). `nodeSelector` or `tolerations` without `runtimeClassName` fail the render. Empty: steps run as before. The home's: `gvisor` on the pool `sandbox` (darkshiftio/gitops `terraform/preprod/google`) |
| `runner.image.repository` / `.tag` / `.digest` | `infrared-runner`, pinned | The image AgentWorkflowRun agent steps run in (`INFRARED_RUNNER_IMAGE`, operator). Steps run as Jobs in `ir-org-<org>` and need that namespace's Secret `model-provider-anthropic` (key `api-key`). With `agent.image` set, the runner's container alone, which holds the step's secrets: the agent's side runs `agent.image`. |
| `agent.image.repository` / `.tag` / `.digest` | `infrared-runner-agent` / `""` / `""` | The agent's side of every agent step on an image of its own (the runner's image split, phase 2; infrared-docs-internal `docs/runner-sandbox-and-image-split.md`): a runner Job's agent container, the copy of the runner's app an `e2e-verify` step's e2e container runs, and the image an Agent Substrate actor's agent image is written from (unless `runner.actors.agentImage` names one), while `runner.image` stays the runner's container's. With its tag or its digest set it is `INFRARED_AGENT_IMAGE` on the operator, rendered as the components' images are, `<image.registry>/<repository>:<tag>@<digest>` (a tag left empty beside a digest is the chart's appVersion); nothing else renders it. Empty, as by default, every container runs `runner.image`, as before. No tag or digest here: the platform release pins both, `infrared-core.agent.image.tag` and `.digest` in the umbrella chart's values, the runner's kpack build released as `infrared-runner-agent`. Outside an umbrella an install's own pin is handed to the gitops template among the components' (`INFRARED_IMAGES`, `agent`). An actor needs it by digest, as it needs `runner.image` |
| `runner.roleImages` | `[]` | The runner images an AgentRole may name in `spec.image`, each a whole reference pinned by digest (`INFRARED_ROLE_IMAGES`, operator, comma-separated, rendered only when set; infrared-docs-internal ADR 0127, decision 7). A step of such a role runs its agent on the role's image, as a Job and as an actor, and its runner container keeps `runner.image`; it never runs on a runner pool. With the list set, the ValidatingAdmissionPolicy `infrared-agentrole-images` refuses an AgentRole written with any other image (a role whose image left the list may still be edited, and the operator starts none of its steps); Argo CD's project for the chart must allow both kinds first. Empty, nothing is rendered and no role may name an image. |
| `runner.codeAudit` | `false` | The code audit role (infrared-docs-internal ADR 0127). On, the operator adds the catalog's `code-audit` AgentRole and AgentWorkflow to every org, both disabled, on `codeAudit.image`, which must then carry a digest: `INFRARED_CATALOG_ROLE_IMAGES` on the operator, and the image joins `runner.roleImages`' list for the operator and the admission policy `infrared-agentrole-images`. Only an org on the Business or Enterprise plan may run it, and every scan waits for an org admin's yes to its cost before it spends model tokens. A render with it on and no digest fails. Off, as by default: nothing renders, and no org gets the role. |
| `codeAudit.image.repository` / `.tag` / `.digest` | `infrared-runner-code-audit` / `""` / `""` | The code audit role's image: the agent image of the same runner commit with VVAH beside it, built from infrared-runner's `roles/code-audit/Dockerfile`. Rendered only while `runner.codeAudit` is on, as `<image.registry>/<repository>:<tag>@<digest>`. No tag and no digest here: the platform release pins both. |
| `runner.goToolchainImage` | `golang:1.27.5@sha256:...` | Image an init container copies a Go toolchain and make from, so agents can build and test Go repos (`INFRARED_GO_TOOLCHAIN_IMAGE`): a Go patch release, pinned by digest. Steps build with `GOTOOLCHAIN=local`, so a repo whose `go.mod` asks for a newer Go than this image's fails to build |
| `runner.helmImage` | `alpine/helm:3.22.2@sha256:...` | Image an init container copies helm from, so agents can lint and template a Product's chart (`INFRARED_HELM_IMAGE`) |
| `runner.permissions` | `""` | How agent steps' tools are checked (`INFRARED_RUNNER_PERMISSIONS`, operator; the runner's `INFRARED_PERMISSIONS`): empty runs a step without permission checks, fenced by the runner's deny lists, as before; `strict` makes the step's AgentRole's allowed tools, with the runner's workspace tools, the agent's whole surface (infrared-docs-internal ADR 0066 D7). A hosted plane sets `strict`. The gitops template does not carry it: a plane's values file keeps it through adoption |
| `runner.bedrock.enabled` | `false` | Agent steps on Claude through Amazon Bedrock (`INFRARED_BEDROCK`, operator, rendered only when true; infrared-operator #85) for each org whose `spec.modelProvider.bedrock` names one of its AWS CloudAccounts, Verified, and a region. The step's runner assumes the account's role with its pod's projected token (audience `sts.amazonaws.com`), so the role trusts the cluster's OIDC issuer for `system:serviceaccount:ir-org-<org>:default`; the agent's container holds no credential, and the org's model tiers name Bedrock model IDs or inference profiles. Off: every org on the Anthropic API with its key, and `modelProvider` ignored. Until the operator reads rollout flags (ADR 0061 decision 9); retired once Bedrock is generally available |
| `runner.anthropicFederation.enabled` | `false` | Agent steps on the Anthropic API with no key, by Workload Identity Federation (`INFRARED_ANTHROPIC_FEDERATION`, operator, rendered only when true; infrared-docs-internal ADR 0106), for each org whose `spec.modelProvider.anthropicFederation` names its Anthropic workspace, service account and federation rule. The operator makes the ServiceAccount `infrared-model` in `ir-org-<org>`, which holds no role, runs the step's pod as it, and mounts its projected token (audience `https://api.anthropic.com`, an hour) in the runner's container alone, which trades it under the rule; the rule trusts the cluster's OIDC issuer for `system:serviceaccount:ir-org-<org>:infrared-model`, and no `ANTHROPIC_API_KEY` is set. Off: every org on its key, and `anthropicFederation` ignored. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `runner.anthropicFederation.organizationID` | `""` | The install's Anthropic organization (`INFRARED_ANTHROPIC_ORGANIZATION_ID`, operator and API, rendered only with `enabled`, which fails the render without it). An ID, not a secret. Enabled, the API writes a federated org's summary story, merge and logo suggestions with an access token traded under its rule (ADR 0106, F8 as amended), and its ClusterRole gets `create` on `serviceaccounts/token` for `infrared-model` and on `serviceaccounts` |
| `runner.stepMCPCredentials.enabled` | `false` | Each agent step that gets Infrared's MCP server carries a credential of its own (`INFRARED_STEP_MCP_CREDENTIALS`, operator, rendered only when true; the incident response's Fix plan, C34): a token the operator mints for the step's attempt, in place of the shared access token (`mcp.access`), recorded in the Secret `infrared-step-tokens` in the release namespace, which the operator alone writes and no template renders, as limited to the run's org and to reading, and revoked when the attempt ends. Which steps get the server is unchanged, and the operator then needs no access Secret. infrared-api and infrared-mcp honour such a token from the Fix plan's C3 and C7: with older ones, a step that carries its own gets no MCP tools and runs without them, so it goes on with them, at 0.2.0. Off: the shared access token, as before |
| `runner.mcpToolsListed.required` | `false` | A role must list the MCP tools it uses (`INFRARED_MCP_TOOLS_LISTED_REQUIRED`, operator, rendered only when true; the security review of 2026-11-21, F28; the incident response's Fix plan, C15): every agent step's `spec.json` carries `mcpToolsListedRequired`, and the runner gives a role that names an MCP server in `mcpServers` and lists none of its tools in `allowedTools` none of them, saying why in the step's log. A role that lists some of a server's tools gets those alone, and one that allows the whole server (`mcp__<name>__*`) all of them, as before; which steps get a server is unchanged. 0.2.0 turns it on by default. Off: such a role gets every tool the server offers, as before, and the step's log warns |
| `runner.mcpServers` | `{}` | MCP servers outside Infrared that agent steps may use, such as the one that reads the install's logs and traces where they are kept (`INFRARED_RUNNER_MCP_SERVERS`, operator, as JSON, rendered only when one is named; workspace TODO 1447): each under the name an AgentRole's `mcpServers` gives it, with `url` (https at a public name on 443), `existingSecret` and `key` (the Secret in the release namespace that holds its bearer token, under `token` unless set) and `tools` (each tool a step may call, by its exact name). Only a step of the platform org gets one, when its AgentRole names it and the run carries no outsider's words, also with `runner.stepMCPCredentials` on: the server knows this one token and answers whoever asks, so give it one that only reads. The agent never holds the token, sees the listed tools alone, and a role may list fewer of them, never more. Where runners' egress is by name, the way to the server is opened for that step alone. An operator older than the one that reads it ignores it. Empty: no step gets one, as before. The gitops template does not carry it |
| `runner.giteaStepsUser.enabled` | `false` | Each org on the chart's Gitea gets a second Gitea user for its agent steps (`INFRARED_GITEA_STEPS_USER` and `INFRARED_GITEA_ADMIN_SECRET`, operator, rendered only when true and `gitea.enabled`; the incident response's Fix plan, C20): the operator makes it as Gitea's site admin (`infrared-gitea-admin`), restricted, with its own team holding write on the org's Product repositories and nothing on its gitops repository, checks that signed in as the user, and only then mints each step's Gitea token as that user instead of the org's bot. Its name and password are in the Secret `gitea-steps` in the org's namespace, which the operator alone writes and no template renders. Without `gitea.enabled` it renders nothing. Off: every step's Gitea token is the org's bot's, as before; one minted as the steps user while it was on is revoked as that user when its step ends |
| `runner.networkPolicy.egressByName.enabled` | `false` | Runners' internet egress by name (ADR 0066 D7; `INFRARED_RUNNER_EGRESS`, operator, as JSON): the runner NetworkPolicy loses its rule for the internet, and the operator writes a GKE `FQDNNetworkPolicy` per host on TCP 443, the model API (`api.anthropic.com`) and `hosts` for every step, and each step's forge, AgentRole hosts (its zones for `$(ZONE_HOSTS)`) and Slack. DNS, Gitea, the registry and infrared-mcp keep their NetworkPolicy rules. Needs GKE Dataplane V2 with FQDN network policy on, and `runner.networkPolicy.enabled` (the render fails without it); a step on a cluster without FQDN network policy dead-letters, saying so. An FQDN policy admits the addresses a host resolves to: a host on a shared front end admits what else those addresses serve. The gitops template does not carry it |
| `runner.networkPolicy.egressByName.hosts` | the Go proxy and checksum database, npm's registry, PyPI's two hosts | Hosts every step may reach besides the model API: names, or a wildcard over one level (`*.example.com`); never an address or a name only the cluster resolves |
| `runner.golangciLintImage` | `golangci/golangci-lint:v2.16.0-alpine@sha256:...` | Image an init container copies golangci-lint from (`/usr/bin/golangci-lint`), into `/tools/bin` on every agent step's `PATH`, so agents can lint Go repos (`INFRARED_GOLANGCI_LINT_IMAGE`, operator; an operator from before infrared-operator's golangci-lint init container ignores it). A v2 release built with a Go at least as new as `runner.goToolchainImage`'s, pinned by digest |
| `runner.e2eImage` | `mcr.microsoft.com/playwright:v1.64.0-noble@sha256:...` | Browser image a Product's end-to-end tests run in: the `e2e` sidecar of its `e2e-verify` step runs the runner's app in it as `--e2e-host` (`INFRARED_E2E_IMAGE`, operator; infrared-docs-internal ADR 0079 and ADR 0080). Playwright's Ubuntu noble image, pinned by tag and digest; empty, or without `@sha256:`, and every `e2e-verify` step is Skipped, saying so |
| `runner.stepSecret.required` | `false` | Each agent step's own keys for its agent and e2e hosts (`INFRARED_STEP_SECRET_REQUIRED`, operator, rendered only when true; the security review of 2026-11-21, F27; the incident response's Fix plan, C19's second half): the operator writes each runner Job's attempt the Secret `<run>-<step>-hosts` in its org's namespace, which no template renders, with two random keys, the agent host's for the runner's and the agent's containers and the e2e host's for the runner's and an `e2e-verify` step's `e2e` container, and the runner image's hosts then serve only a caller that proves its key, so no other process on the pod's loopback, the agent's among them, takes the e2e host's run with the Product's e2e Secret. A runner image before the keys reads neither, and its hosts serve as before. An Agent Substrate actor's and a runner pool's agent host get none. Off: no step gets a key, and the hosts serve their first caller, as before. 0.2.0 turns it on by default |
| `podSecurityContext` | runAsNonRoot, seccomp RuntimeDefault | Pod security for every component |
| `containerSecurityContext` | read-only root fs, drop ALL, no privilege escalation, seccomp RuntimeDefault | Container security for every component |
| `commonLabels` | `{}` | Extra labels on every resource |
| `<c>.image.repository` | `infrared-<c>` | Repository under `image.registry` (`<c>` = operator, api, ui, mcp) |
| `<c>.image.tag` | `""` (appVersion) | Image tag |
| `<c>.image.digest` | `""` | `sha256:...`; renders `repo:tag@digest`. The operator's image is also handed to it (`INFRARED_OPERATOR_IMAGE`), which the backup CronJob runs |
| `<c>.replicas` | `1` | Replicas (the operator uses leader election, so >1 is safe) |
| `<c>.extraArgs` / `<c>.extraEnv` | `[]` | Extra container args / env |
| `<c>.resources` | small requests, memory limits | Container resources |
| `<c>.serviceAccount.annotations` | `{}` | ServiceAccount annotations |
| `<c>.service.port` | operator 8081, api/mcp 8080, ui 80 | Service port |
| `ui.service.type` | `ClusterIP` | Type of the primary Service |
| `ui.extensions` | `[]` | Extensions in the UI's rail, proxied at `/ext/<id>/<path>/` after sign-in: `id`, `title`, `icon`, `upstream` (FQDN:port), `paths` (default `[v1, ui]`), `entry` (default `/ext/<id>/ui/entry.js`), `proxySecret` (`existingSecret` and `key`, default `secret`: the extension's own proxy secret, which the UI sends it alone as `X-Infrared-Proxy-Secret`, `INFRARED_EXT_PROXY_SECRET_<ID>`), `badge` (optional: `path`, `field`, `label`, a count on the rail item while the rollout flag `extensionBadges` is on; and `alert`, optional: `field`, `label`, `labelOne`, a banner from the same answer while `extensionBanners` is on too), `simple` (optional boolean, default `false`: the extension is in the simple view's rail too while the rollout flag `simpleViewExtensions` is on, sent in `/extensions.json` only when `true`), `roles` (optional: the extension's role words, each to the lower-case addresses of the Workspace groups whose active people hold it; `INFRARED_EXTENSION_ROLES` on the API, and `X-Infrared-Roles` to the extension while the rollout flag `extensionRoles` is on). See "Extensions" |
| `ui.extensionsProxySecret.existingSecret` / `.key` | `""` / `secret` | Deprecated: the Secret whose value the UI sends as `X-Infrared-Proxy-Secret` to every extension without a `proxySecret` of its own (`INFRARED_EXT_PROXY_SECRET`); required while one has none. See "Extensions" |
| `<c>.podAnnotations`, `nodeSelector`, `tolerations`, `affinity`, `topologySpreadConstraints` | empty | Scheduling |
| `<c>.podSecurityContext` / `<c>.containerSecurityContext` | unset | Per-component override of the shared security contexts |
| `operator.moveIssueToHydratedRepo` | `false` | Move a Change to the Product repo its hydration names (`INFRARED_MOVE_ISSUE_TO_HYDRATED_REPO`, operator): an issue opened without a repo on a Product of several repos is transferred (GitHub) or copied with the original closed (Gitea) to the repo the work is in, before triage; off, hydration's repo is only recorded and a person moves the Change |
| `summaryvideo.liveScene` | `false` | Make a shipped Change's summary video closing scene, "What's in it" (its people, checks, scan and build), again each time the deployment carrying it runs Healthy in a new zone (`INFRARED_SUMMARY_VIDEO_LIVE_SCENE`, operator, infrared-docs-internal ADR 0084 D7): one card and one spoken line, about a tenth of a cent each; off keeps the scene the video was made with. Needs `summaryvideo.enabled` |
| `summaryvideo.illustrations` | `false` | Open up to two list scenes of a summary video (a Change's criteria or test output; an org summary's Product, people or health card) on a picture of an invented machine the light image model draws in one house style, pushed in before the scene's card (`INFRARED_SUMMARY_VIDEO_ILLUSTRATIONS`, operator; infrared-summary-video `src/illustrate.mjs`): about 3.4 cents a picture, at most about 7 cents a video, in the org's monthly cap; off, the videos are as before. Needs `summaryvideo.enabled` |
| `summaryvideo.placement` | `{}` | Where the videos' Jobs run (`INFRARED_SUMMARY_VIDEO_PLACEMENT`, operator, as JSON): a node selector, tolerations, `runtimeClassName`, and the resources of the two containers that work, `prepare` and `compose`. A video draws its frames on one to two CPUs for minutes, so beside Infrared's own services it can starve them. Not Spot nodes: a video whose node goes fails, and opens an Incident. Empty: the scheduler places them anywhere, as before |
| `summaryvideo.store` | `volume` | Where the API keeps the videos and pictures (ADR 0087 D4 and D7; `INFRARED_MEDIA_STORE`, API and operator): `volume`, on its own volume, as before; `both`, on the volume and in the stores' bucket `media`, every write to both, while the API copies each file between them and counts it only once its copy reads back the same size and sha256 (Usage, Storage shows how far); `objectStore`, new files in the bucket alone, the volume mounted read-only and still read for any file not yet verified there. The API reads the bucket with the S3 identity `media`'s key from the Secret `infrared-media-s3`, which the gitops template copies into the release namespace; it serves every file itself, never at a presigned URL. `both` and `objectStore` need `stores.enabled` and `summaryvideo.enabled`: the render fails without them. The volume's claim stays (`helm.sh/resource-policy: keep`) until a person deletes it; leave `objectStore` through `both`. Off (`volume`) in every 0.1 release |
| `summaryvideo.storage.mount` | `true` | Mount the API's media volume in its pod. It is ReadWriteOnce, so while it is mounted every API pod runs on one node, and a rollout's new pod needs room for a second API there. `false` leaves the volume, `INFRARED_MEDIA_DIR` and the node affinity out, so the new pod takes any node with room and the API rolls out with no gap under the default `api.strategy`. It needs `summaryvideo.store: objectStore`: the render fails without it. Set it once the API's log says "every file on the volume is verified in the bucket", since a file the bucket lacks is not served any more. The claim and its files stay until a person deletes the claim; `true` mounts it again |
| `operator.previewFallback` | `false` | Replace a poor environment preview (`INFRARED_PREVIEW_FALLBACK`, operator): a zone snapshot of a sign-in or error page, or one mostly one colour, is kept as a card drawn from the Product's logo and name, marked generated with the reason; off keeps every screenshot as taken |
| `operator.followUps` | `false` | File what a Change's plan leaves for later (`INFRARED_FOLLOW_UPS`, operator, rendered only when true; catalog `v0.55.0`): once the Change's triage is approved, each follow-up its planning step returned (`status.steps[].followUps`) is opened as an issue on the Change's repo, in order, labelled `infrared:follow-up` and recorded on the triage step as evidence; when the Change merges, the first one still open gets `needs-hydration`, one at a time (on Gitea the operator starts that run itself). Filing never stops the Change. A step reports follow-ups only on a runner image that carries them. Off: the follow-ups stay on the step and nothing is filed or started. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `operator.readOrgRepos` | `false` | Let a plan and a build read the org's other Products (`INFRARED_READ_ORG_REPOS`, operator, rendered only when true; catalog `v0.56.0`): a step that plans or builds a Change as a Job is told the org's other Products' repos (at most 12, alphabetically) and the names, never the values, of their zones' variables and secrets, and gets a read-only credential for each apart from its own token (on GitHub an installation token with `contents: read` for exactly those repos; on Gitea a `read:repository` token of the org's steps user, revoked with the step). A Product it cannot read is named with the reason. A run that carries an outsider's words, a support desk's run and a review, report or resolve step get none. Reading needs a runner image that carries it. Off: a step reads its own Product alone. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `operator.supersedeWaitingRuns` | `false` | Cancel a run a newer one has taken the place of (`INFRARED_SUPERSEDE_WAITING_RUNS`, operator, rendered only when true; infrared-operator `api/v0.159.0`, workspace TODO 798): a run waiting for a person (`AwaitingApproval` or `DeadLettered`) is cancelled by Infrared, as `ir run cancel` cancels one, its reason naming what took its place, when a newer scheduled run of the same AgentWorkflow on the same Product (or Team) starts, both started by a schedule, neither carrying a Change nor following a deployment; or, for a run that follows a deployment not yet in production, once a newer Release of its Product is Released. A Change never cancels another, and a run a person started is never cancelled. Off: nothing is cancelled and nothing is watched. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `operator.deadLetterExpiry` | `true` | Expire a dead-lettered run nobody retried (`INFRARED_DEAD_LETTER_EXPIRY`, operator; infrared-operator `api/v0.164.0`, workspace TODO 948): after its org's `spec.runs.deadLetterExpiryDays` (7 when unset, never when 0) the run ends Cancelled with the outcome `expired` and a message naming Infrared, as its cleanup and never a person's cancel, and a catalog rename it held back goes on. An org admin chooses the days in Settings, Models and runs, Stopped requests. On by default since workspace TODO 1372; `false` keeps a dead-lettered run waiting for ever, for now. Deprecated: the key goes in a later release |
| `operator.giteaGoModules` | `false` | Let a Product on Gitea whose Go code imports a private module of its org build with it (`INFRARED_GITEA_GO_MODULES`, operator, rendered only when true; workspace TODO 1489): the operator writes `gitea-git-credentials-<org>` (`service.binding/git-credentials`) in the org's builds namespace (`builds-<org>` or shared `builds`, never listed on the builder ServiceAccount), holding the org's read-only Gitea bot token scoped to its Gitea host alone, and binds it with portless `GOPRIVATE` (and `GIT_CONFIG_*` `insteadOf` where the build's Gitea fetch address differs from `https://<host>`) on scaffolded `go` and `auto` kpack Images on Gitea, excluding `node`, `static` and GitHub Products. Off: builds get neither, as before. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `operator.agentIssuesSkipTriage` | `false` | Start a small issue Infrared's own agent filed without a person's triage (`INFRARED_AGENT_ISSUES_SKIP_TRIAGE`, operator, rendered only when true; infrared-operator `api/v0.159.0`, workspace TODO 798): the triage step of a Change whose issue the org's own forge bot opened (the GitHub App's `<slug>[bot]`, or the Gitea bot user), labelled `source:<role>` by the report step that filed it and `size:S` and `infrared:arch-reviewed` by hydration, passes by itself, as `spec.triage: agent` passes it. Where follow-ups are filed and the plan left some of the issue for later, it waits for a person all the same. Off: triage waits for a person as before. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `operator.agentGate` | `false` | Let an agent's `APPROVED` stand in for a person at a human step that names it (`INFRARED_AGENT_GATE`, operator, rendered only when true; infrared-operator `api/v0.183.0`, infrared-docs-internal ADR 0115, workspace TODO 1027): a human step whose `agent` names an earlier `approve` step passes by itself, approved by that step's AgentRole (`decidedBy: agent:<AgentRole>`), only where the run's Product has the step's gate off (the work gate, in the catalog's approval workflow), and only when the approve step Succeeded with `APPROVED` at the pull request's head as it is now, in a Change of one repo, a ci step passed at that same commit and none failed, and its AgentRole is enabled. The merge then merges the commit the agent judged, pinned, so a push in between sends the run back to review. Off: every human step that names an agent waits for a person, even with its gate off, its message carrying the agent's latest verdict. It stays off until the owner turns it on, install by install. Until the operator reads rollout flags (ADR 0061 decision 9) |
| `operator.approveWithoutReview` | `false` | Let a Product's work gate pass without review where the Product asks for it (`INFRARED_APPROVE_WITHOUT_REVIEW`, operator, rendered only when true; infrared-operator #296, workspace TODO 1200): pr-dangerous-approver, the operator itself, with no model call, passes the human step of `gate: work` of a Product whose `spec.approveWithoutReview` is `agents` (its agent Changes) or `all` (a pull request a person opened too, once a ci step passed at its head), records it as approved without review (verdict `APPROVED WITHOUT REVIEW`, `decidedBy: unreviewed:pr-dangerous-approver`), skips the Product's `approve` steps, and pins the merge to the head it passed at, a line in the squash commit saying so. Never at a plan, production or spend gate, with the work gate off, after a failed step, for a Change of several repos, or on the platform Product (kind platform, or a zone whose target is `controlPlane`), which the CRD refuses too. Off: the field is read nowhere, every work gate that is on waits for a person, and approve steps run. A permanent switch, not a rollout flag: off by default everywhere, and saas1 keeps it off until an org-level control exists |
| `operator.giteaReviewUser.enabled` | `false` | Each org on the chart's Gitea gets a Gitea user for Infrared's approvals at the forge (`INFRARED_GITEA_REVIEW_USER` and `INFRARED_GITEA_ADMIN_SECRET`, operator, rendered only when true and `gitea.enabled`): the operator makes it as Gitea's site admin (`infrared-gitea-admin`), restricted, with no repositories or organizations of its own, on its own team that reads the code and pull requests of the org's Product repositories and nothing of its gitops repository. Just before the operator merges a pull request of a Product on Gitea it approves it as that user, at the commit the gate approved, so a protected branch that asks for one approval counts Infrared's. The user opens no pull request, is never a step's token and never in a run's pod. Its name and password are in the Secret `gitea-review` in the org's namespace, which the operator alone writes and reads and no template renders. Without `gitea.enabled` it renders nothing. Off: no such user is made and no approval is posted, as before |
| `operator.dockerfileBuilds` | `{enabled: false, registries: [], buildkitImage: "", craneImage: ""}` | Build a commit with a `Dockerfile` at its repo's root from it (`INFRARED_DOCKERFILE_BUILDS`, operator, compact JSON rendered only when enabled; infrared-docs-internal ADR 0123, infrared-operator #225): the Release checks the Dockerfile against `registries` (empty: the operator's defaults) and refuses one it will not build, naming the line and making no pod; else it runs a trusted fetch, the BuildKit build (no credential, egress to the internet alone) and a trusted crane push in the org's builds namespace, and tags the pushed digest as it tags kpack's. Needs `builds.placement.runtimeClassName` (the render fails without it). `buildkitImage` and `craneImage` are pinned by digest (the schema refuses a tag alone); with no `buildkitImage` every Dockerfile build is refused, with no `craneImage` the operator's own pin is used. Off: a repo with a Dockerfile builds with kpack, as today |
| `operator.teamSync.adopt` | `[]` | Teams Infrared did not make that the install hands to an access group (`INFRARED_TEAM_SYNC_ADOPT`, operator, compact JSON rendered only when the list is not empty; workspace TODO 1361). The GitHub team sync (ADR 0042) adds an access group's people only to a team whose description carries the mark Infrared wrote when it made the team for that access group, `Kept by Infrared: team <access group> of org <org>.`, and refuses every other team, adding no one and saying why on the access group. Each entry, `{org, accessGroup, forge: github, owner, team}` (the owner is the GitHub organization, the team its slug), hands one such team to one access group: the sync adds its people to the team and removes no one. A team is handed to one access group, and an access group one team on a forge: the schema refuses a key, a name or a forge the operator does not read, and the render fails on a team or an access group listed twice, as the operator stops at start. Only this value hands a team over, never the API, and it cannot hand over a team that carries the mark: editing or removing the mark in the team's description on GitHub is how its owners take a team back from Infrared, and the only fix after an access group is renamed (the team is kept again once its mark names the new name). Empty: no team Infrared did not make gains anyone |
| `operator.declinedOutcomes` | `true` | End a request the org's policy forbids as Declined (`INFRARED_DECLINED_OUTCOMES`, operator; infrared-docs-internal ADR 0076): a step that answers `DECLINE` ends itself and the run Failed with `status.outcome.kind: declined`, never dead-lettered, and its issue is told why and closed as not planned. On by default; `false` keeps `DECLINE` handled as `BLOCK` for now. Deprecated: the key goes in a later release |
| `operator.supportDesk` | `false` | Answer orgs' support desks (`INFRARED_SUPPORT_DESK`, operator; infrared-docs-internal ADR 0082): a run infrared-api starts for a customer's message in an org's Chatwoot gets the conversation, waits for the conversation's earlier run and runs with strict permissions, and the operator, never the run, answers in the desk as its agent bot (typing, then the reply, or a private note, the label `needs-person` and the conversation open), with the token in the org's Secret `infrared-support-desk`. It sets the Installation's condition `SupportDesk`, without which the API refuses a desk's messages, and needs the API's rollout flag `supportSignals`. Off, a support run fails before its step and nothing is posted |
| `operator.supportResearch` | `false` | Research support conversations for the people who answer them (`INFRARED_SUPPORT_RESEARCH`, operator; workspace TODO 680): a hand-off the operator posts starts a run of the org's `support-research` workflow, and the API starts one for a customer's later message while a person has the conversation. Each waits for a minute of quiet, runs one at a time, three a conversation and ten an org a day, with strict permissions, and the operator, never the run, posts its findings and a suggested reply in the desk as a private note a person reads before replying, with the labels `researching` and `researched`. It sets the Installation's condition `SupportResearch`, which the API reads, and needs `operator.supportDesk`: the render fails without it. Off, a research run fails before its step and nothing is posted |
| `operator.supportFixes` | `false` | Ask each support research step for a typed plan beside its findings (`INFRARED_SUPPORT_FIXES`, operator; workspace TODO 750, infrared-docs-internal ADR 0092): api, platform, reply and issue actions, each with why, its read, its undo and whether the customer could do it, which the operator lists under `Plan:` in the research note and Support shows behind `SUPPORT_FIXES`; nothing applies them. Needs `operator.supportResearch`: the render fails without it. Off, no plan is asked for, as before |
| `operator.supportSettle` | `false` | Resolve a support conversation once it is settled (`INFRARED_SUPPORT_SETTLE`, operator; workspace TODO 925): when a customer writes after a person has answered them, the research also says whether they need anything more, and the operator resolves the conversation when they do not and nobody has written since, with a private note saying why. The customer is told nothing, and their next message in the chat opens a case as always. Needs `operator.supportResearch`: the render fails without it. Off, a conversation stays open until a person resolves it, as before |
| `operator.metricsStorage` | `""` | The size of the install's own metrics store (`INFRARED_METRICS_STORAGE`, operator; infrared-docs-internal ADR 0075): the gitops template gives it to VMSingle's claim, or on k3s with the stores to its `emptyDir`; a whole number above zero of `Mi`, `Gi` or `Ti`, e.g. `40Gi`. Empty keeps the template's own, `10Gi`. A claim grows where its storage class allows and never shrinks: the VictoriaMetrics operator refuses a size below the claim's, so a claim grown by hand needs this set to at least its size |
| `operator.rbac.extraRules` | `[]` | Rules appended to the generated operator ClusterRole |

`values.schema.json` rejects unknown keys and malformed digests.

### Stripe's webhook endpoint

With `billing.stripe.enabled`, a person makes one webhook endpoint at Stripe for the install, at
`<the API's address>/v1/webhooks/stripe`, in the mode of its key (a sandbox's endpoint for a sandbox key), and puts its
signing secret in the Secret `billing.stripe.secretName` as `webhook-secret`. The API has no periodic pass while it has
the secret (infrared-docs-internal ADR 0118), so the endpoint subscribes to every one of these events:

| Event | What the API does |
|---|---|
| `checkout.session.completed` | A card saved on the card page becomes the way to pay and a paused plan resumes; a licence paid for is minted |
| `checkout.session.expired` | A licence's payment page that expired unpaid cancels the licence |
| `customer.subscription.created`, `.updated`, `.deleted`, `.paused`, `.resumed`, `.trial_will_end` | The plan's state, its period and its seats; a licence's renewal and its end |
| `customer.updated` | The customer's way to pay and address: a card added or removed in the portal, tax turned on once there is an address |
| `payment_method.attached` | A card attached outside the card page becomes the way to pay, and a paused plan resumes |
| `invoice.created` | The period's last model key maintenance is reported while its invoice is a draft, so it is on that invoice |
| `invoice.paid`, `invoice.payment_failed` | The plan's state after a charge; a licence's renewal minted |

Every event is a nudge: the API reads the org's plan or the licence from Stripe again, so one delivered twice, late or
out of order changes nothing a fresh read would not.

## RBAC

- **operator**: ClusterRole whose rules are generated from infrared-operator
  `config/rbac/role.yaml` (kubebuilder markers), the backup CronJob's among
  them, plus a Role for leader election in the release namespace. With
  `edgeNodes.enabled` (`templates/operator/edge-nodes-rbac.yaml`), which no
  marker generates: a ClusterRole on `edgenodes`, their status and their
  finalizers, and a Role in `edgeNodes.namespace` alone on Config Connector's
  `computeinstances`, delete among the verbs, and to get Secrets. Each node's
  registry login (`edgeNodes.registry`), a Secret in its org's namespace, and
  `edge_publisher`'s, the Secret `registry-edge-publisher` in the release
  namespace, are written and read under the generated rules on Secrets: no rule
  changed. With `addressBlocks.enabled`
  (`templates/operator/address-blocks-rbac.yaml`), no marker's either: a
  ClusterRole on `addressblocks`, delete among the verbs, their status and their
  finalizers. With `managedWorkstations.enabled`
  (`templates/operator/managed-workstations-rbac.yaml`), no marker's either: a
  ClusterRole to read `workstations` and `workstationplaces`, to patch the first
  and to patch the status of both, without delete.
- **api**: ClusterRole over every `infrared.darkshift.io` resource and status,
  `BreakGlass`, `User`, `GitConnector` and `AddressBlock` among them;
  zones' Ingresses get/list and, on a Gateway edge, their HTTPRoutes get (a
  zone's links); Deployments, StatefulSets, CronJobs and CloudNativePG
  Clusters and Backups get/list (the platform by layer: Infrared's own
  Deployments, Gitea, Argo CD's controller and repo server, the stores'
  Postgres and its backups, the CronJob that copies the buckets and the
  operator's backup CronJob); namespaces get/list/create (organizations live in `ir-org-*` namespaces);
  secrets get/list/create/update/patch, and delete of the one Secret named
  `telemetry-token`, anywhere (the install's telemetry token in `monitoring`,
  which `PUT /v1/telemetry` with `enabled: false` deletes, ADR 0069 T6; the
  namespace is the gitops template's and does not exist when the chart
  installs, so no Role can live there). The secrets rule is cluster-wide in this
  skeleton; P2 narrows it to the release namespace and the `ir-org-*` namespaces.
  Under it the API reads the token of its security alerts' webhook, key `token`
  of the Secret `infrared-security-alert-webhook` in the release namespace
  (infrared-docs-internal ADR 0133), which the install writes and no template
  renders.
- **ui**, **mcp**: no Kubernetes API access (no token is mounted).
- **infrared-backup** (always): the ServiceAccount the operator's backup Jobs
  run as, and a ClusterRole that may get and list every `infrared.darkshift.io`
  resource, namespaces, Secrets and ConfigMaps, and nothing else.
- **infrared-restore** (with `restore.enabled`; with Google Cloud Storage the
  identity that reads the bucket, as `infrared-gitea-restore` is for its Job):
  ClusterRole that may get, list,
  watch, create, update and patch every `infrared.darkshift.io` resource,
  namespaces, Secrets and ConfigMaps, create events, and, by name, scale the
  Deployment `gitea` and read the Job `infrared-gitea-restore`; it deletes
  nothing. Every right is in the one ClusterRoleBinding `infrared-restore`,
  which the operator deletes when the restore is complete.
  **infrared-gitea-restore**: a Role that may get the ConfigMap
  `infrared-restore`, and nothing else.

## Keeping the chart in step with the operator

```bash
make sync-operator OPERATOR_REF=<commit>   # hack/sync-operator.sh --ref <commit> [../infrared-operator]
make sync-operator                         # the clone's origin/main as it last fetched it, never its HEAD
INFRARED_OPERATOR_DIR=<another clone> make sync-operator OPERATOR_REF=<commit>
hack/sync-operator.sh --check              # writes nothing: is the chart the commit Chart.yaml records?
```

reads one commit of infrared-operator, its committed tree and never the
working tree: it copies `config/crd/bases/*.yaml` into `charts/infrared/crds/`,
replaces the rules between the markers in `templates/operator/clusterrole.yaml`
with those from `config/rbac/role.yaml`, and records the commit in `Chart.yaml`
as the annotation `infrared.darkshift.io/operator-commit`. Sync from the
operator commit the platform release ships, once `make manifests` there is
committed (infrared-operator's `make verify` fails while it is not). Without
`OPERATOR_REF` it takes the clone's `origin/main` as the clone last fetched it,
never the clone's HEAD, which may be any branch or an old `main`: fetch there
first. The line it prints names the commit, its date and its subject, and it
warns when the commit is not on `origin/main` (a pull request's commit, which a
squash merge leaves off `main`, may never be in a clone again). A sync takes
every CRD and every rule of the commit, so the chart is never part one commit
and part another. Review and commit the diff with the operator change it came
from. `--check` exits 1 and names each CRD, the rules or the annotation that a
sync would change. `make verify` runs it against the recorded commit: it fails
when `INFRARED_OPERATOR_DIR` names a clone without that commit, and otherwise
prints that it skipped wherever the clone beside this one does not hold it.

## Development

```bash
make deps       # vendor the gitea chart at Chart.lock's version, its sha256 checked
make verify     # make deps, shell checks, the operator's CRDs and rules against the recorded commit, helm lint, helm template (13 value sets), assertions, kubeconform
make template   # render with defaults
scripts/compare-render.sh origin/main                  # this tree's renders against another ref's, CRDs aside
scripts/compare-render.sh origin/main --include-crds   # ...and the CRDs
scripts/compare-render.sh v0.1.0-alpha.290 --as-this-version   # ...that ref given this tree's chart version: a version bump and nothing else
```

CI (`.github/workflows/ci.yml`) runs `make verify` on every PR and on `main`.

## Releasing

1. Bump `version` (and `appVersion` if the components moved) in `charts/infrared/Chart.yaml`.
   A release that takes a new gitops template sets `gitops.templateVersion` to
   that template's tag in the same change, so the template is tagged first. The
   default always names a released tag, never a commit.
2. Merge, then tag `v<version>` (e.g. `v0.1.0`).
3. `.github/workflows/release.yml` verifies, checks the tag matches the chart
   version, and pushes to `oci://ghcr.io/darkshiftio/charts`.

Component images are not built here: kpack builds them on darkshift-build
(darkshiftio/gitops) and `scripts/release-tag.sh` there produces the pins.

### Pre-releases from a branch

`.github/workflows/publish-prerelease.yml` publishes the chart of a branch,
on demand, as `<version>.oneinstall.<run number>`: for `0.1.0-alpha.92` in
`Chart.yaml`, run 7 publishes `0.1.0-alpha.92.oneinstall.7`. Semver puts that
above `0.1.0-alpha.92` and below the next release, so successive runs sort
upward, a cluster whose gitops repo pins the base version or an older one moves
up to it, and no pre-release ever outranks a later release for `--devel`. It
never pushes a tag, so `release.yml` never fires. Install it by its exact
version:

```bash
gh workflow run publish-prerelease.yml -R darkshiftio/infrared-chart --ref <branch>
helm template infrared oci://ghcr.io/darkshiftio/charts/infrared --version 0.1.0-alpha.92.oneinstall.7 -n infrared
```

## License

Copyright 2026 darkshift. All rights reserved.
