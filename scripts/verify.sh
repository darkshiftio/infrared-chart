#!/usr/bin/env bash
# ======================================================================
# What has to stay true about the chart, asserted rather than eyeballed.
# Needs: helm (v3.8+ or v4), kubeconform. Run via `make verify`; CI runs it too.
# ======================================================================
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
chart="$root/charts/infrared"
out="${OUT_DIR:-$root/out/verify}"
mkdir -p "$out"
fail=0
ok()   { printf '  ok   %s\n' "$*"; }
bad()  { printf '  FAIL %s\n' "$*"; fail=1; }
skip() { printf '  skip %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

step "shell"
for f in "$root"/hack/*.sh "$root"/scripts/*.sh; do
  rel="${f#"$root"/}"
  if bash -n "$f"; then ok "bash -n $rel"; else bad "bash -n $rel"; fi
done
if command -v shellcheck >/dev/null; then
  if shellcheck "$root"/hack/*.sh "$root"/scripts/*.sh; then ok shellcheck; else bad shellcheck; fi
fi

# The gitea chart, vendored by make deps (hack/deps.sh) at Chart.lock's version.
step "dependencies"
if "$root/hack/deps.sh" --check; then ok "charts/ holds the gitea chart Chart.lock names, its sha256 checked"
else bad "dependencies: run make deps"; fi

# crds/ and the operator ClusterRole's generated rules are one infrared-operator
# commit's, the one Chart.yaml records (hack/sync-operator.sh writes both). The
# commit is read from INFRARED_OPERATOR_DIR, which must hold it, or else from a
# clone of infrared-operator beside this one; where that does not hold it, as in
# this public repo's own CI, the check says it skipped. The script warns when
# the commit is not on the clone's origin/main.
step "the operator's CRDs and rules (Chart.yaml's infrared.darkshift.io/operator-commit)"
op_dir="${INFRARED_OPERATOR_DIR:-$root/../infrared-operator}"
op_commit="$(yq '.annotations["infrared.darkshift.io/operator-commit"] // ""' "$chart/Chart.yaml")"
if [[ ! "$op_commit" =~ ^[0-9a-f]{40}$ ]]; then
  bad "Chart.yaml's infrared.darkshift.io/operator-commit is '$op_commit', not a full commit: run hack/sync-operator.sh --ref <commit>"
elif ! git -C "$op_dir" cat-file -e "$op_commit^{commit}" 2>/dev/null; then
  if [[ -n "${INFRARED_OPERATOR_DIR:-}" ]]; then
    bad "INFRARED_OPERATOR_DIR names $op_dir, which holds no infrared-operator commit $op_commit: fetch it there (git -C $op_dir fetch origin), or name a clone that holds it"
  else
    skip "crds/ and the generated rules against infrared-operator $op_commit: no clone at $op_dir holds that commit (fetch it there to check; with INFRARED_OPERATOR_DIR set, a missing commit fails)"
  fi
elif "$root/hack/sync-operator.sh" --check --ref "$op_commit" "$op_dir"; then
  ok "crds/ and the generated rules are infrared-operator ${op_commit:0:12}'s, byte for byte"
else
  bad "crds/ or the generated rules differ from infrared-operator ${op_commit:0:12}, the commit Chart.yaml records (above)"
fi

# A fresh install outside AWS passes its secrets with --set-file, from files
# that end in a newline; these stand in for them.
printf 'ci-password\n' >"$out/ci-password"
printf '  ci-cloudflare-token\n\n' >"$out/ci-cloudflare-token"
# A second Cloudflare token, for the zone of the tenants' domain alone (ADR 0063).
printf '  ci-cloudflare-domain-token\n\n' >"$out/ci-cloudflare-domain-token"
printf 'ci-backup-key-id\n' >"$out/ci-backup-key-id"
printf 'ci-backup-secret\n' >"$out/ci-backup-secret"
backup_key=(--set-file "platformTokens.backupAccessKeyId=$out/ci-backup-key-id"
  --set-file "platformTokens.backupSecretAccessKey=$out/ci-backup-secret")
# The code index's GitHub App: its ID, its installation's and its private key,
# as an install passes them from SSM.
printf '5116570\n' >"$out/ci-app-id"
printf ' 166002914\n' >"$out/ci-app-installation-id"
printf 'ci-app-key\n\n' >"$out/ci-app-key"
app_key=(--set-file "platformTokens.codeIndexGithubAppId=$out/ci-app-id"
  --set-file "platformTokens.codeIndexGithubAppInstallationId=$out/ci-app-installation-id"
  --set-file "platformTokens.codeIndexGithubAppPrivateKey=$out/ci-app-key")
install=(-f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/install-values.yaml"
  --set-file "imageCredentials.password=$out/ci-password"
  --set-file "platformTokens.cloudflareApiToken=$out/ci-cloudflare-token" "${backup_key[@]}")
# The same install with its backups in Google Cloud Storage: no key, the Jobs'
# ServiceAccounts reach the bucket; Barman's archive is not offered there.
install_gcs=(-f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/install-values.yaml"
  --set-file "imageCredentials.password=$out/ci-password"
  --set-file "platformTokens.cloudflareApiToken=$out/ci-cloudflare-token"
  --set "backup.bucket=darkshift-preprod-backup,backup.endpoint=https://storage.googleapis.com,backup.region=us-central1"
  --set backup.postgres.archive=false)

step "helm lint"
for v in "" ci/digests-values.yaml ci/adopted-values.yaml ci/ecr-values.yaml ci/extensions-values.yaml ci/extensions-shared-values.yaml ci/extensions-own-values.yaml ci/ghcr-values.yaml ci/stores-adopted-values.yaml ci/registry-token-values.yaml ci/aws-values.yaml ci/flags-values.yaml ci/client-address-proof-values.yaml ci/storage-layout-values.yaml ci/media-object-store-values.yaml ci/gcs-object-store-values.yaml ci/security-evidence-values.yaml ci/mcp-shared-public-values.yaml ci/billing-values.yaml ci/address-blocks-values.yaml ci/visitor-limit-values.yaml; do
  if helm lint --strict "$chart" ${v:+-f "$chart/$v"} >"$out/lint.log" 2>&1; then
    ok "lint ${v:-defaults}"
  else
    cat "$out/lint.log"; bad "lint ${v:-defaults}"
  fi
done
if helm lint --strict "$chart" "${install[@]}" >"$out/lint.log" 2>&1; then ok "lint install (ghcr + install values, secrets by --set-file)"
else cat "$out/lint.log"; bad "lint install"; fi
gitea=(-f "$chart/ci/gitea-values.yaml")
adopted=(-f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/adopted-values.yaml" -f "$chart/ci/stores-adopted-values.yaml")
if helm lint --strict "$chart" "${install[@]}" "${gitea[@]}" >"$out/lint.log" 2>&1; then ok "lint install with Gitea"
else cat "$out/lint.log"; bad "lint install with Gitea"; fi
if helm lint --strict "$chart" "${adopted[@]}" -f "$chart/ci/gitea-adopted-values.yaml" >"$out/lint.log" 2>&1; then ok "lint Gitea after adoption"
else cat "$out/lint.log"; bad "lint Gitea after adoption"; fi
backups=(-f "$chart/ci/backup-values.yaml")
restore=(-f "$chart/ci/restore-values.yaml")
if helm lint --strict "$chart" "${install[@]}" "${gitea[@]}" "${backups[@]}" "${restore[@]}" >"$out/lint.log" 2>&1; then ok "lint a restore with Gitea and backups"
else cat "$out/lint.log"; bad "lint a restore with Gitea and backups"; fi
if helm lint --strict "$chart" "${install_gcs[@]}" "${gitea[@]}" "${backups[@]}" "${restore[@]}" --set backup.postgres.archive=false >"$out/lint.log" 2>&1; then ok "lint a restore with Gitea and backups in Google Cloud Storage"
else cat "$out/lint.log"; bad "lint a restore with Gitea and backups in Google Cloud Storage"; fi
if helm lint --strict "$chart" "${install[@]}" -f "$chart/ci/code-index-values.yaml" "${app_key[@]}" >"$out/lint.log" 2>&1; then
  ok "lint install with the code index, its record and its GitHub App"
else cat "$out/lint.log"; bad "lint install with the code index"; fi

step "helm template"
helm template infrared "$chart" -n infrared --include-crds >"$out/defaults.yaml"
helm template infrared "$chart" -n infrared --include-crds -f "$chart/ci/digests-values.yaml" >"$out/digests.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/adopted-values.yaml" >"$out/adopted.yaml"
# The MCP Secrets under names of a person's own choosing.
helm template infrared "$chart" -n infrared --set mcp.existingSecret=ci-mcp-token,mcp.access.existingSecret=ci-mcp-access \
  >"$out/mcp-existing.yaml"
# The shared-token /mcp back on infrared-mcp's public listener (C33).
helm template infrared "$chart" -n infrared -f "$chart/ci/mcp-shared-public-values.yaml" >"$out/mcp-shared-public.yaml"
# The API restarting in place, for a shape with no room for a second API pod.
helm template infrared "$chart" -n infrared --set api.strategy.type=Recreate >"$out/api-recreate.yaml"
# Billing through Stripe (infrared-docs-internal ADR 0118).
helm template infrared "$chart" -n infrared -f "$chart/ci/billing-values.yaml" >"$out/billing.yaml"
# Flags (ADR 0058) as a plane's values file sets them, and its int again from
# --set, which Helm reads as an int64 where a values file gives a float64.
helm template infrared "$chart" -n infrared -f "$chart/ci/flags-values.yaml" >"$out/flags.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/flags-values.yaml" --set api.flags.ciCount=1000000 >"$out/flags-set.yaml"
helm template other "$chart" -n ir-test >"$out/other.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/ecr-values.yaml" >"$out/ecr.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/extensions-values.yaml" >"$out/extensions.yaml"
# Every extension on the one secret they shared before each had its own (C30),
# every extension on its own, and that with the shared Secret still named.
helm template infrared "$chart" -n infrared -f "$chart/ci/extensions-shared-values.yaml" >"$out/extensions-shared.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/extensions-own-values.yaml" >"$out/extensions-own.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/extensions-own-values.yaml" \
  --set ui.extensionsProxySecret.existingSecret=infrared-ext-proxy >"$out/extensions-own-leftover.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" >"$out/ghcr.yaml"
# A Google install: the registry token, and after Argo CD adopts the release.
helm template infrared "$chart" -n infrared -f "$chart/ci/registry-token-values.yaml" >"$out/registry-token.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/registry-token-values.yaml" -f "$chart/ci/adopted-values.yaml" \
  -f "$chart/ci/stores-adopted-values.yaml" >"$out/registry-token-adopted.yaml"
# A control plane on AWS (ADR 0033): ECR's images, chart and token, on an EC2
# node's role (hostNetwork); on EKS through IRSA (roleArn); and once Argo CD has
# adopted it, from the values the gitops template writes (no `cloud`: the ECR
# registry, chart repository and token are handed on).
helm template infrared "$chart" -n infrared -f "$chart/ci/aws-values.yaml" >"$out/aws.yaml"
helm template infrared "$chart" -n infrared --set cloud=aws,registryToken.aws.region=us-east-1 \
  --set registryToken.aws.roleArn=arn:aws:iam::977456087177:role/ci-registry-reader >"$out/aws-irsa.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/adopted-values.yaml" -f "$chart/ci/stores-adopted-values.yaml" \
  --set image.registry=977456087177.dkr.ecr.us-east-1.amazonaws.com \
  --set gitops.chartRepository=977456087177.dkr.ecr.us-east-1.amazonaws.com/charts \
  --set registryToken.aws.region=us-east-1,registryToken.registry=977456087177.dkr.ecr.us-east-1.amazonaws.com >"$out/aws-adopted.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" >"$out/install.yaml"
# What Argo CD renders once it adopts a release outside AWS: the template's
# values carry the registry, the pins and the pull secret's name, and no secret.
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/adopted-values.yaml" >"$out/ghcr-adopted.yaml"
# ...and once the template's Application carries the stores, the backup bucket
# and the components left out as well.
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/adopted-values.yaml" \
  -f "$chart/ci/stores-adopted-values.yaml" >"$out/stores-adopted.yaml"
# The backup bucket's key alone, without a Cloudflare token.
helm template infrared "$chart" -n infrared "${backup_key[@]}" >"$out/backup-key.yaml"
# Gitea as the forge: a fresh install, and what Argo CD renders once it adopts it.
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" >"$out/gitea.yaml"
helm template infrared "$chart" -n infrared "${adopted[@]}" -f "$chart/ci/gitea-adopted-values.yaml" >"$out/gitea-adopted.yaml"
helm template infrared "$chart" -n infrared --set summaryvideo.enabled=false >"$out/no-videos.yaml"
# Backups: a fresh install with Gitea and every backup setting; without Gitea;
# and what Argo CD renders once it adopts the first, whose `infrared`
# Application carries the same backup values. And a restore at install, of the
# newest backup at or before a time, and of one backup by its stamp.
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" "${backups[@]}" >"$out/backups.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${backups[@]}" >"$out/backups-nogitea.yaml"
# The Application carries the cluster's name, the install's.
helm template infrared "$chart" -n infrared "${adopted[@]}" -f "$chart/ci/gitea-adopted-values.yaml" "${backups[@]}" \
  --set managementCluster.name=ci-install >"$out/backups-adopted.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" "${backups[@]}" "${restore[@]}" >"$out/restore.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" "${backups[@]}" "${restore[@]}" \
  --set restore.from= --set restore.point=20261006T010500Z >"$out/restore-point.yaml"
# The same backups and restore with the bucket in Google Cloud Storage: the
# values after ci/backup-values.yaml turn Barman's archive off again.
helm template infrared "$chart" -n infrared "${install_gcs[@]}" "${gitea[@]}" "${backups[@]}" \
  --set backup.postgres.archive=false >"$out/backups-gcs.yaml"
helm template infrared "$chart" -n infrared "${install_gcs[@]}" "${gitea[@]}" "${backups[@]}" "${restore[@]}" \
  --set backup.postgres.archive=false >"$out/restore-gcs.yaml"
# Substrate's test actors turned on: at install, and once the template's
# Application carries substrate.testActors as well.
helm template infrared "$chart" -n infrared "${install[@]}" --set substrate.testActors=true >"$out/test-actors.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/adopted-values.yaml" \
  -f "$chart/ci/stores-adopted-values.yaml" --set substrate.testActors=true >"$out/test-actors-adopted.yaml"
# Infrared's code index on: at install with its record alone (no token), with
# the install's tokens and its GitHub App, and with a record that names no ref;
# once the template's Application carries codeIndex and
# platformTokens.existingSecret; as a template from before that carries
# codeIndex alone; and with the record in values as an org's values file might.
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/code-index-values.yaml" >"$out/code-index.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" -f "$chart/ci/code-index-values.yaml" "${app_key[@]}" \
  >"$out/code-index-install.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/code-index-values.yaml" \
  --set codeIndex.knowledge.ref= >"$out/code-index-main.yaml"
code_index_adopted=(-f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/adopted-values.yaml"
  -f "$chart/ci/stores-adopted-values.yaml" -f "$chart/ci/code-index-adopted-values.yaml")
helm template infrared "$chart" -n infrared "${code_index_adopted[@]}" >"$out/code-index-adopted.yaml"
helm template infrared "$chart" -n infrared "${code_index_adopted[@]}" --set platformTokens.existingSecret= \
  >"$out/code-index-adopted-old.yaml"
helm template infrared "$chart" -n infrared "${code_index_adopted[@]}" \
  --set codeIndex.knowledge.url=https://github.com/example-org/knowledge.git >"$out/code-index-adopted-record.yaml"
# The name named by hand as well: listed once.
helm template infrared "$chart" -n infrared --set stores.enabled=true --set registry.address=10.43.0.50:5000 \
  --set 'components.disabled={substrate-test-actors}' >"$out/test-actors-named.yaml"
# The stores on the cluster's one node: at install, once the template's
# Application carries stores.singleNode, and the setting without the stores.
helm template infrared "$chart" -n infrared "${install[@]}" --set stores.singleNode=true >"$out/single-node.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/adopted-values.yaml" \
  -f "$chart/ci/stores-adopted-values.yaml" --set stores.singleNode=true >"$out/single-node-adopted.yaml"
helm template infrared "$chart" -n infrared --set stores.singleNode=true >"$out/single-node-no-stores.yaml"
# A Change that follows the repo its hydration names.
helm template infrared "$chart" -n infrared --set operator.moveIssueToHydratedRepo=true >"$out/move-issues.yaml"
# Security evidence: the switch and the producers' images, handed on only with enabled.
helm template infrared "$chart" -n infrared -f "$chart/ci/security-evidence-values.yaml" >"$out/security-evidence.yaml"
helm template infrared "$chart" -n infrared --set security.evidence.images.syft=registry.example.org/anchore/syft:v1.56.0-debug@sha256:1111111111111111111111111111111111111111111111111111111111111111 >"$out/security-evidence-off.yaml"
# The platform's own images get evidence (security.evidence.platform, ADR 0093 D1): only with
# security.evidence.enabled too, so neither switch alone turns it on.
helm template infrared "$chart" -n infrared --set security.evidence.enabled=true >"$out/security-evidence-no-platform.yaml"
helm template infrared "$chart" -n infrared --set security.evidence.platform.enabled=true >"$out/security-evidence-platform-alone.yaml"
# Another attempt at an image's evidence Job (security.evidence.retry): only with
# security.evidence.enabled too.
helm template infrared "$chart" -n infrared --set security.evidence.retry.enabled=true >"$out/security-evidence-retry-alone.yaml"
# Grype's database from a copy in the install's registry (security.evidence.grypeCopy): only
# with security.evidence.enabled too.
helm template infrared "$chart" -n infrared --set security.evidence.grypeCopy.enabled=true >"$out/security-evidence-grype-copy-alone.yaml"
# Agent steps on Amazon Bedrock for the orgs that ask (runner.bedrock.enabled).
helm template infrared "$chart" -n infrared --set runner.bedrock.enabled=true >"$out/bedrock.yaml"
# Agent steps on the Anthropic API by each org's federation, keyless (runner.anthropicFederation, ADR 0106).
helm template infrared "$chart" -n infrared --set runner.anthropicFederation.enabled=true \
  --set runner.anthropicFederation.organizationID=8a3c0f0e-1d2b-4c5d-9e6f-7a8b9c0d1e2f >"$out/anthropic-federation.yaml"
# Each agent step's own MCP credential (runner.stepMCPCredentials, the Fix plan's
# C34), with the code index, where steps get Infrared's MCP server at all.
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/code-index-values.yaml" \
  --set runner.stepMCPCredentials.enabled=true >"$out/step-mcp-credentials.yaml"
# The same without the code index: every org's step reads its own org through
# infrared-mcp's code listener with its own token (workspace TODO 493).
helm template infrared "$chart" -n infrared --set runner.stepMCPCredentials.enabled=true >"$out/step-mcp-alone.yaml"
# A role lists the MCP tools it uses (runner.mcpToolsListed.required, the Fix
# plan's C15), with the code index, where steps get Infrared's MCP server at all.
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/code-index-values.yaml" \
  --set runner.mcpToolsListed.required=true >"$out/mcp-tools-listed.yaml"
# An MCP server of the install's own for agent steps (runner.mcpServers,
# workspace TODO 1447).
mcp_server=(--set runner.mcpServers.observability.url=https://mcp.example.com/api/mcp
  --set runner.mcpServers.observability.existingSecret=agent-tools-observability
  --set 'runner.mcpServers.observability.tools={view_logs,query_logs}')
helm template infrared "$chart" -n infrared "${mcp_server[@]}" >"$out/mcp-servers.yaml"
# Each org's own Gitea user for its agent steps (runner.giteaStepsUser, the Fix
# plan's C20): with the chart's Gitea, and without it, where it renders nothing.
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" --set runner.giteaStepsUser.enabled=true \
  >"$out/gitea-steps-user.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" --set runner.giteaStepsUser.enabled=true >"$out/gitea-steps-user-nogitea.yaml"
# Each org's own Gitea user for Infrared's approvals at the forge (operator.giteaReviewUser):
# with the chart's Gitea, with the steps user too, and without Gitea, where it renders nothing.
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" --set operator.giteaReviewUser.enabled=true \
  >"$out/gitea-review-user.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" --set operator.giteaReviewUser.enabled=true \
  --set runner.giteaStepsUser.enabled=true >"$out/gitea-review-steps-user.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" --set operator.giteaReviewUser.enabled=true >"$out/gitea-review-user-nogitea.yaml"
# An org's agent steps as Agent Substrate actors (runner.actors, infrared-docs-internal
# ADR 0089): its hosts the runners' egress hosts, or its own, and an agent image given.
helm template infrared "$chart" -n infrared --set runner.actors.enabled=true >"$out/actors.yaml"
helm template infrared "$chart" -n infrared --set runner.actors.enabled=true --set 'runner.actors.hosts={proxy.golang.org}' \
  --set "runner.actors.agentImage=registry.example.com/infrared-runner:v1-agent@sha256:0000000000000000000000000000000000000000000000000000000000000041" \
  >"$out/actors-hosts.yaml"
# The WorkerPool agents elastic (runner.actors.maxWorkers, ADR 0089 slice 2).
helm template infrared "$chart" -n infrared --set runner.actors.enabled=true --set runner.actors.minWorkers=1 \
  --set runner.actors.maxWorkers=10 >"$out/actors-elastic.yaml"
# A platform Product's production outside the install (operator.externalZones, ADR 0067 D6).
helm template infrared "$chart" -n infrared --set operator.externalZones=true >"$out/external-zones.yaml"
# A poor environment preview becomes a card drawn from the Product's assets (operator #74).
helm template infrared "$chart" -n infrared --set operator.previewFallback=true >"$out/preview-fallback.yaml"
# What a Change's plan leaves for later is filed and started (operator.followUps, catalog v0.55.0).
helm template infrared "$chart" -n infrared --set operator.followUps=true >"$out/follow-ups.yaml"
# A plan and a build read the org's other Products (operator.readOrgRepos, catalog v0.56.0).
helm template infrared "$chart" -n infrared --set operator.readOrgRepos=true >"$out/read-org-repos.yaml"
# A run waiting for a person is cancelled once a newer one takes its place (operator.supersedeWaitingRuns, TODO 798).
helm template infrared "$chart" -n infrared --set operator.supersedeWaitingRuns=true >"$out/supersede-waiting-runs.yaml"
# A small issue Infrared's own agent filed passes triage by itself (operator.agentIssuesSkipTriage, TODO 798).
helm template infrared "$chart" -n infrared --set operator.agentIssuesSkipTriage=true >"$out/agent-issues-skip-triage.yaml"
# An agent's APPROVED stands in for a person at a human step that names it, its gate off (operator.agentGate, ADR 0115).
helm template infrared "$chart" -n infrared --set operator.agentGate=true >"$out/agent-gate.yaml"
# A Product's work gate passes without review where it asks for it (operator.approveWithoutReview, TODO 1200).
helm template infrared "$chart" -n infrared --set operator.approveWithoutReview=true >"$out/approve-without-review.yaml"
# A Product on Gitea whose Go code imports a private module of its org builds with it (operator.giteaGoModules, TODO 1489),
# with the CRDs as defaults has them, so the two hold the same objects.
helm template infrared "$chart" -n infrared --include-crds --set operator.giteaGoModules=true >"$out/gitea-go-modules.yaml"
# Valkey, the API's shared cache, which the gitops template runs (cache.valkey.enabled, ADR 0122), with the
# CRDs as defaults has them, so the two hold the same objects.
helm template infrared "$chart" -n infrared --include-crds --set cache.valkey.enabled=true >"$out/valkey.yaml"
# A summary's closing scene follows its deployment (summaryvideo.liveScene, ADR 0084 D7).
helm template infrared "$chart" -n infrared --set summaryvideo.liveScene=true >"$out/live-scene.yaml"
helm template infrared "$chart" -n infrared --set summaryvideo.liveScene=true,summaryvideo.enabled=false >"$out/live-scene-no-videos.yaml"
# Up to two list scenes a video open on a picture (summaryvideo.illustrations).
helm template infrared "$chart" -n infrared --set summaryvideo.illustrations=true >"$out/illustrations.yaml"
helm template infrared "$chart" -n infrared --set summaryvideo.illustrations=true,summaryvideo.enabled=false >"$out/illustrations-no-videos.yaml"
# The videos' Jobs on nodes of the install's choice (summaryvideo.placement, workspace TODO 1426).
video_placement=(--set-json 'summaryvideo.placement={"nodeSelector":{"darkshift.io/pool":"agents"},"tolerations":[{"key":"darkshift.io/pool","operator":"Equal","value":"ci","effect":"NoSchedule"}],"resources":{"requests":{"cpu":"1"}}}')
helm template infrared "$chart" -n infrared "${video_placement[@]}" >"$out/video-placement.yaml"
helm template infrared "$chart" -n infrared "${video_placement[@]}" --set summaryvideo.enabled=false >"$out/video-placement-no-videos.yaml"
# One path per org and kind in every store, and the storage policies
# (infrared-docs-internal ADR 0087): as an install turns them on, and without
# the stores. And where the API keeps its videos and pictures
# (summaryvideo.store, ADR 0087 D4 and D7): both, and objectStore.
helm template infrared "$chart" -n infrared -f "$chart/ci/storage-layout-values.yaml" >"$out/storage-layout.yaml"
helm template infrared "$chart" -n infrared --set stores.orgLayout.enabled=true,stores.policies.enabled=true >"$out/storage-layout-no-stores.yaml"
# The window the move may stop Zot in (stores.orgLayout.window, ADR 0087,
# Updates, 2026-11-18): handed on with the layout, never without.
helm template infrared "$chart" -n infrared -f "$chart/ci/storage-layout-values.yaml" \
  --set stores.orgLayout.window=2026-11-20T03:00:00Z >"$out/storage-layout-window.yaml"
helm template infrared "$chart" -n infrared --set stores.enabled=true,stores.orgLayout.window=2026-11-20T03:00:00Z >"$out/storage-layout-window-off.yaml"
helm template infrared "$chart" -n infrared --set stores.enabled=true,summaryvideo.store=both >"$out/media-both.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/media-object-store-values.yaml" >"$out/media-object-store.yaml"
# ...and with the media volume left out of the API's pod (summaryvideo.storage.mount, workspace TODO 678).
helm template infrared "$chart" -n infrared -f "$chart/ci/media-object-store-values.yaml" \
  --set summaryvideo.storage.mount=false >"$out/media-unmounted.yaml"
# The stores' objects outside the cluster (stores.objectStore), and a restore of such an install.
helm template infrared "$chart" -n infrared -f "$chart/ci/gcs-object-store-values.yaml" >"$out/gcs-object-store.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/gcs-object-store-values.yaml" --set restore.enabled=true >"$out/gcs-object-store-restore.yaml"
# A request the org's policy forbids ends Declined by default; false keeps DECLINE handled as
# BLOCK (operator.declinedOutcomes, ADR 0076).
helm template infrared "$chart" -n infrared --set operator.declinedOutcomes=false >"$out/declined-outcomes.yaml"
# A dead-lettered run nobody retried expires by default; false keeps it waiting for ever
# (operator.deadLetterExpiry, TODO 948 and 1372).
helm template infrared "$chart" -n infrared --set operator.deadLetterExpiry=false >"$out/dead-letter-expiry-off.yaml"
# The operator answers orgs' support desks only when asked (operator.supportDesk, ADR 0082).
helm template infrared "$chart" -n infrared --set operator.supportDesk=true >"$out/support-desk.yaml"
# The operator researches support conversations only when asked, beside its desks (operator.supportResearch, TODO 680).
helm template infrared "$chart" -n infrared --set operator.supportDesk=true,operator.supportResearch=true >"$out/support-research.yaml"
# The operator asks research for a typed plan only when asked, beside its research (operator.supportFixes, TODO 750).
helm template infrared "$chart" -n infrared --set operator.supportDesk=true,operator.supportResearch=true,operator.supportFixes=true \
  >"$out/support-fixes.yaml"
# The operator resolves a settled support conversation only when asked, beside its research (operator.supportSettle).
helm template infrared "$chart" -n infrared --set operator.supportDesk=true,operator.supportResearch=true,operator.supportSettle=true \
  >"$out/support-settle.yaml"
# The size of the install's own metrics store, which the operator hands the
# gitops template (operator.metricsStorage, ADR 0075, lane H).
helm template infrared "$chart" -n infrared --set operator.metricsStorage=40Gi >"$out/metrics-storage.yaml"
# Install telemetry (ADR 0069): the Installation's seed, the Product the install's
# own Incidents open on, and a plane of the install's own, with a trailing slash.
helm template infrared "$chart" -n infrared \
  --set "installation.telemetry.url=https://infrared.example.com/api/v1/telemetry/write,installation.telemetry.platform=demo-mac" \
  --set "observability.platformProduct=infrared-platform,telemetry.plane=https://plane.example.com/" >"$out/telemetry.yaml"
# ...and no plane at all.
helm template infrared "$chart" -n infrared --set telemetry.plane= --set telemetry.installsMax=0 >"$out/no-plane.yaml"
# The callers' own names (workspace TODO 745): a plane of record's public write
# address and where callers outside the install reach its API, each with a
# trailing slash.
helm template infrared "$chart" -n infrared \
  --set "telemetry.publicURL=https://telemetry.example.com/,api.callersURL=https://hooks.example.com/,telemetry.installsMax=250" >"$out/callers.yaml"
# The tools agent steps copy in, from an install's own images, as a mirror names them.
mirror_go='registry.example.com/golang:1.26.10@sha256:0000000000000000000000000000000000000000000000000000000000000031'
mirror_lint='registry.example.com/golangci/golangci-lint:v2.15.0-alpine@sha256:0000000000000000000000000000000000000000000000000000000000000032'
helm template infrared "$chart" -n infrared --set "runner.goToolchainImage=$mirror_go,runner.golangciLintImage=$mirror_lint" \
  >"$out/runner-tools.yaml"
helm template infrared "$chart" -n infrared --set runner.e2eImage= >"$out/no-e2e-image.yaml"
ok "rendered defaults, digests, adopted, mcp-existing, mcp-shared-public, other-release, ecr, extensions, extensions-shared, extensions-own, extensions-own-leftover, ghcr, install, ghcr-adopted, stores-adopted, backup-key, gitea, gitea-adopted, backups, backups-nogitea, backups-adopted, backups-gcs, restore, restore-point, restore-gcs, test-actors, test-actors-adopted, test-actors-named, single-node, single-node-adopted, single-node-no-stores, move-issues, security-evidence, security-evidence-off, security-evidence-no-platform, security-evidence-platform-alone, security-evidence-retry-alone, security-evidence-grype-copy-alone, bedrock, anthropic-federation, step-mcp-credentials, step-mcp-alone, mcp-tools-listed, mcp-servers, gitea-steps-user, gitea-steps-user-nogitea, gitea-review-user, gitea-review-steps-user, gitea-review-user-nogitea, actors, actors-hosts, actors-elastic, external-zones, preview-fallback, follow-ups, read-org-repos, supersede-waiting-runs, agent-issues-skip-triage, agent-gate, approve-without-review, gitea-go-modules, valkey, live-scene, live-scene-no-videos, illustrations, illustrations-no-videos, storage-layout, storage-layout-no-stores, storage-layout-window, storage-layout-window-off, media-both, media-object-store, media-unmounted, declined-outcomes, dead-letter-expiry-off, support-desk, metrics-storage, code-index, code-index-install, code-index-main, code-index-adopted, code-index-adopted-old, code-index-adopted-record, registry-token, registry-token-adopted, aws, aws-irsa, aws-adopted, runner-tools, no-e2e-image, telemetry, no-plane, callers"

# envs <render>: every literal env entry of a render as NAME=value, one per line,
# into <render>.env, for assertions on the operator's inputs.
envs() {
  awk '/^ +- name: [A-Z0-9_]+$/ {n=$3; next} n && /^ +value: / {sub(/^ +value: /, ""); print n "=" $0} {n=""}' \
    "$out/$1.yaml" >"$out/$1.env"
}
for f in defaults digests ecr ghcr install ghcr-adopted stores-adopted gitea gitea-adopted backups backups-adopted backups-gcs restore restore-point restore-gcs \
    test-actors test-actors-adopted test-actors-named single-node single-node-adopted single-node-no-stores move-issues security-evidence security-evidence-off security-evidence-no-platform security-evidence-platform-alone security-evidence-retry-alone security-evidence-grype-copy-alone bedrock anthropic-federation step-mcp-credentials step-mcp-alone mcp-tools-listed mcp-servers gitea-steps-user gitea-steps-user-nogitea gitea-review-user gitea-review-steps-user gitea-review-user-nogitea actors actors-hosts actors-elastic external-zones preview-fallback follow-ups read-org-repos supersede-waiting-runs agent-issues-skip-triage agent-gate approve-without-review gitea-go-modules valkey live-scene live-scene-no-videos illustrations illustrations-no-videos declined-outcomes dead-letter-expiry-off support-desk support-research support-fixes support-settle metrics-storage \
    storage-layout storage-layout-no-stores storage-layout-window storage-layout-window-off media-both media-object-store media-unmounted gcs-object-store \
    code-index code-index-install code-index-adopted registry-token registry-token-adopted aws aws-irsa aws-adopted runner-tools telemetry no-plane callers mcp-shared-public; do envs "$f"; done
# secret <render> <Secret> <key>: that key of that Secret, decoded.
secret() {
  awk -v s="$2" -v k="$3" '
    /^---/ {n=""} /^  name: / {n=$2}
    n == s && $1 == k":" {gsub(/"/, "", $2); print $2}' "$out/$1.yaml" | base64 --decode
}

step "assertions"
check() { # check <file> <description> <grep -E pattern> [count]
  local n; n="$(grep -cE -- "$3" "$out/$1" || true)"
  if [[ -n "${4:-}" ]]; then
    if [[ "$n" == "$4" ]]; then ok "$2"; else bad "$2 (found $n, want $4)"; fi
  elif (( n > 0 )); then ok "$2"
  else bad "$2"; fi
}
check defaults.yaml "UI Service is named exactly 'infrared', port 80 -> http" '^  name: infrared$'
check defaults.yaml "default images are the pinned preprod builds" 'image: us-central1-docker\.pkg\.dev/darkshift-preprod/infrared/infrared-(operator|api|ui|mcp):v0\.1\.0-alpha\.[0-9]+@sha256:[0-9a-f]{64}$' 4
check defaults.yaml "operator runs steps in the pinned runner" 'value: "us-central1-docker\.pkg\.dev/darkshift-preprod/infrared/infrared-runner:v0\.1\.0-alpha\.[0-9]+@sha256:[0-9a-f]{64}"$' 1
check defaults.yaml "Go toolchain image a Go patch release, pinned by digest" 'value: "golang:1\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}"$' 1
check defaults.yaml "operator knows the API's cluster address for alert webhooks" 'value: "http://infrared-api.infrared.svc:8080"$' 1
check defaults.yaml "the API and the operator's release guard read SLOs from VictoriaMetrics" 'value: "http://vmsingle-victoria-metrics-k8s-stack.monitoring.svc:8428"$' 2
check defaults.yaml "API reads runner pod logs" '^    resources: \["pods/log"\]$' 1
check defaults.yaml "four Deployments" '^kind: Deployment$' 4
check defaults.yaml "generated Secrets: setup, session, mcp token, api tokens" '^  name: infrared-(setup|session|mcp-token|api-tokens)$' 4
check defaults.yaml "CRDs included" '^kind: CustomResourceDefinition$'
# The operator writes installation.edge to spec.edge: without the field in the
# CRD, the API server would drop it (synced from an operator that has it).
check defaults.yaml "Installation CRD has spec.edge" '^              edge:$' 1
check defaults.yaml "operator runs with --leader-elect" '^            - --leader-elect$' 1
check defaults.yaml "mcp runs 'serve'" '^            - serve$' 1
check defaults.yaml "UI proxies to infrared-api" 'value: "http://infrared-api:8080"'
check defaults.yaml "UI proxies to infrared-mcp" 'value: "http://infrared-mcp:8080"'
check defaults.yaml "every container read-only root fs" 'readOnlyRootFilesystem: true' 4
check defaults.yaml "every container drops ALL" 'drop:$' 4
check defaults.yaml "cluster name default" 'value: "infrared-mgmt"'
check digests.yaml "pinned images render tag@digest" 'image: us-central1-docker\.pkg\.dev/darkshift-preprod/infrared/infrared-(operator|api|ui|mcp):v0.1.0@sha256:[0-9a-f]{64}$' 4
check digests.yaml "pull secret on every pod" '^        - name: ghcr-pull$' 4
check digests.yaml "first pull secret handed to the operator" 'value: "ghcr-pull"' 1
check digests.yaml "extra operator rule appended" '^  - ci.example.com$' 1
check digests.yaml "external URL passed to the api" 'value: "https://infrared.example.com"' 1
check adopted.yaml "adoption renders no Secrets" '^kind: Secret$' 0
check defaults.yaml "mcp access Secret generated" '^  name: infrared-mcp-access$' 1
check ecr.yaml "ECR registry prefixes every image" 'image: 977456087177\.dkr\.ecr\.us-east-1\.amazonaws\.com/infrared-(operator|api|ui|mcp):' 4
check ecr.yaml "ECR pinned operator renders tag@digest" 'image: 977456087177\.dkr\.ecr\.us-east-1\.amazonaws\.com/infrared-operator:v0\.1\.0@sha256:[0-9a-f]{64}$' 1
check ecr.yaml "ECR values need no pull secret" 'imagePullSecrets:' 0
# A cluster outside AWS: every image from ghcr by digest, one pull secret for every pod and runner Job.
check ghcr.yaml "ghcr registry prefixes every component, pinned by digest" 'image: ghcr\.io/darkshiftio/infrared-(operator|api|ui|mcp):one-install-[0-9a-f]{7}@sha256:[0-9a-f]{64}$' 4
check ghcr.yaml "operator runs steps in the ghcr runner, pinned by digest" 'value: "ghcr\.io/darkshiftio/infrared-runner:one-install-[0-9a-f]{7}@sha256:[0-9a-f]{64}"$' 1
check ghcr.yaml "the one pull secret on every pod" '^        - name: ghcr-pull$' 4
check ghcr.yaml "the pull secret handed to the operator for runner Jobs" 'value: "ghcr-pull"' 1
check ghcr.yaml "nothing pulls from ECR" '977456087177' 0
# has <file> <description> <whole line, fixed string> [count]
has() {
  local n; n="$(grep -cxF -- "$3" "$out/$1" || true)"
  if [[ "$n" == "${4:-1}" ]]; then ok "$2"; else bad "$2 (found $n, want ${4:-1})"; fi
}
ghcr_pins='{\"api\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000022\",\"tag\":\"one-install-0000002\"},\"mcp\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000024\",\"tag\":\"one-install-0000004\"},\"operator\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000021\",\"tag\":\"one-install-0000001\"},\"runner\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000025\",\"tag\":\"one-install-0000005\"},\"ui\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000023\",\"tag\":\"one-install-0000003\"}}'
# The operator hands a registry other than the default, and every pin, to the
# gitops template (INFRARED_IMAGE_REGISTRY, INFRARED_IMAGES), which writes them
# into the `infrared` Application, so Argo CD keeps them once it adopts the release.
has ghcr.env "registry outside AWS handed to the operator" 'INFRARED_IMAGE_REGISTRY="ghcr.io/darkshiftio"'
has ghcr.env "every pin handed to the operator, as JSON" "INFRARED_IMAGES=\"$ghcr_pins\""
# The operator runs the backup CronJob in its own image, read from here.
has ghcr.env "the operator's own image handed to it, by tag and digest" \
  'INFRARED_OPERATOR_IMAGE="ghcr.io/darkshiftio/infrared-operator:one-install-0000001@sha256:0000000000000000000000000000000000000000000000000000000000000021"'
check defaults.env "the operator's own image handed to it, the default pin" \
  '^INFRARED_OPERATOR_IMAGE="us-central1-docker\.pkg\.dev/darkshift-preprod/infrared/infrared-operator:v0\.1\.0-alpha\.[0-9]+@sha256:[0-9a-f]{64}"$' 1
# The tools every agent step's init containers copy into /tools (runner.*Image):
# Go and make from a Go patch release (steps build with GOTOOLCHAIN=local), and
# golangci-lint from a v2 release's alpine image, each pinned by digest.
check defaults.env "agent steps' Go toolchain, a Go patch release pinned by digest" \
  '^INFRARED_GO_TOOLCHAIN_IMAGE="golang:1\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}"$' 1
check defaults.env "agent steps' golangci-lint, a v2 release pinned by digest" \
  '^INFRARED_GOLANGCI_LINT_IMAGE="golangci/golangci-lint:v2\.[0-9]+\.[0-9]+-alpine@sha256:[0-9a-f]{64}"$' 1
check ghcr-adopted.env "after adoption the operator still gets golangci-lint's image" '^INFRARED_GOLANGCI_LINT_IMAGE="golangci/golangci-lint:' 1
has runner-tools.env "an install's own Go toolchain image handed to the operator" "INFRARED_GO_TOOLCHAIN_IMAGE=\"$mirror_go\""
has runner-tools.env "an install's own golangci-lint image handed to the operator" "INFRARED_GOLANGCI_LINT_IMAGE=\"$mirror_lint\""
# The browser image e2e-verify steps run a Product's end-to-end tests in (ADR 0080):
# Playwright's noble image by tag and digest, on by default; empty renders none.
check defaults.env "e2e-verify steps' browser image, Playwright noble pinned by digest" \
  '^INFRARED_E2E_IMAGE="mcr\.microsoft\.com/playwright:v1\.[0-9]+\.[0-9]+-noble@sha256:[0-9a-f]{64}"$' 1
check no-e2e-image.yaml "no browser image when runner.e2eImage is empty" 'INFRARED_E2E_IMAGE' 0
check ghcr.yaml "no pull Secret without imageCredentials" '^type: kubernetes\.io/dockerconfigjson$' 0
has ghcr-adopted.env "after adoption the operator still gets the registry" 'INFRARED_IMAGE_REGISTRY="ghcr.io/darkshiftio"'
has ghcr-adopted.env "after adoption the operator still gets every pin" "INFRARED_IMAGES=\"$ghcr_pins\""
check ghcr-adopted.yaml "after adoption no Secret is rendered, so the install's stay as they are" '^kind: Secret$' 0
check ghcr-adopted.yaml "after adoption every pod still pulls with the pull secret" '^        - name: ghcr-pull$' 4
# The default registry: the chart version's own pins, nothing handed on (and the
# default in values.yaml matches infrared.defaultRegistry).
for f in defaults digests; do
  check "$f.env" "$f: no registry or pins handed to the operator" '^INFRARED_(IMAGE_REGISTRY|IMAGES)=' 0
done
# ECR was the default before 0.1.0-alpha.146; now it is another registry, handed on like ghcr's.
has ecr.env "ecr: the registry handed to the operator" 'INFRARED_IMAGE_REGISTRY="977456087177.dkr.ecr.us-east-1.amazonaws.com"'
# The Installation's edge and previews, and the two Secrets rendered from values:
# none of it by default, so the default render is what it was.
check defaults.env "no edge or previews by default" '^INFRARED_(EDGE|PREVIEWS)=' 0
check defaults.yaml "no pull Secret by default" '^type: kubernetes\.io/dockerconfigjson$' 0
check defaults.yaml "no platform tokens Secret by default" '^  name: infrared-platform-tokens$' 0
# A fresh install from one values file: everything the operator writes to the
# Installation, and every token where it is used.
has install.env "the edge the operator writes to spec.edge" 'INFRARED_EDGE="gateway"'
has install.env "the previews the operator writes to spec.previews, as JSON" \
  'INFRARED_PREVIEWS="{\"domain\":\"preview.example.com\",\"managedRoots\":[],\"signInURL\":\"https://infrared.example.com\"}"'
has install.env "the gitops template at a commit" 'INFRARED_GITOPS_TEMPLATE_VERSION="0123456789abcdef0123456789abcdef01234567"'
# The template the chart was released with reaches the API from Chart.yaml,
# whatever a values file sets gitops.templateVersion to (workspace TODO 687),
# and is the same version as values.yaml's default.
release_template="$(yq '.annotations["infrared.darkshift.io/gitops-template"]' "$chart/Chart.yaml")"
has install.env "the API follows the chart's own template, not the values file's" \
  "INFRARED_GITOPS_TEMPLATE_RELEASE=\"$release_template\""
if [[ "$release_template" == "$(yq '.gitops.templateVersion' "$chart/values.yaml")" ]]; then
  ok "the Chart.yaml template annotation equals gitops.templateVersion"
else bad "the Chart.yaml annotation infrared.darkshift.io/gitops-template differs from values.yaml's gitops.templateVersion: set both"; fi
has install.env "a trailing slash on the registry is trimmed" 'INFRARED_IMAGE_REGISTRY="ghcr.io/darkshiftio"'
check install.yaml "images name the registry without a double slash" 'ghcr\.io/darkshiftio//' 0
check install.yaml "pull Secret named by imagePullSecrets[0], a dockerconfigjson" '^type: kubernetes\.io/dockerconfigjson$' 1
check install.yaml "the pull Secret is ghcr-pull" '^  name: ghcr-pull$' 1
check install.yaml "platform tokens in Secret infrared-platform-tokens" '^  name: infrared-platform-tokens$' 1
check install.yaml "every Secret from values is kept, like the generated ones, and the media volume" '^    helm\.sh/resource-policy: keep$' 8
# Summary videos are provisioned by default and switched on by a platform admin
# (Installation spec.summaryVideos); summaryvideo.enabled=false provisions none of them.
check defaults.yaml "summary videos provisioned by default: the media volume" '^  name: infrared-media$' 1
check defaults.yaml "the API (for Settings, Install features) and the operator are told the Gemini key's Secret" '^            - name: INFRARED_SUMMARY_VIDEO_GEMINI_SECRET$' 2
check defaults.yaml "the operator runs the video pipeline" '^            - name: INFRARED_SUMMARY_VIDEO_IMAGE$' 1
check defaults.yaml "the API rolls with no pod down: a new pod is ready before the old one stops" '^      maxUnavailable: 0$' 1
check defaults.yaml "no Deployment of the chart's own is recreated" '^    type: Recreate$' 0
check defaults.yaml "with its ReadWriteOnce media volume, the API's new pod goes to the running pod's node" '^            topologyKey: kubernetes\.io/hostname$' 1
check no-videos.yaml "summaryvideo.enabled=false: the API is placed anywhere" '^            topologyKey: kubernetes\.io/hostname$' 0
check no-videos.yaml "summaryvideo.enabled=false: no media volume" '^  name: infrared-media$' 0
check no-videos.yaml "summaryvideo.enabled=false: no video settings for the API or the operator" 'INFRARED_(MEDIA_DIR|SUMMARY_VIDEO_)' 0
want_auth="$(printf 'ci-reader:ci-password' | base64)"
got="$(secret install ghcr-pull .dockerconfigjson)"
if [[ "$got" == "{\"auths\":{\"ghcr.io\":{\"auth\":\"$want_auth\",\"password\":\"ci-password\",\"username\":\"ci-reader\"}}}" ]]; then
  ok "pull Secret holds one ghcr.io entry, the password trimmed"
else bad "pull Secret's .dockerconfigjson is not the one ghcr.io entry expected"; fi
if [[ "$(secret install infrared-platform-tokens cloudflare-api-token)" == ci-cloudflare-token ]]; then
  ok "Cloudflare token under key cloudflare-api-token, whitespace trimmed"
else bad "infrared-platform-tokens' cloudflare-api-token is not the token, trimmed"; fi
if [[ "$(secret install infrared-platform-tokens backup-access-key-id)" == ci-backup-key-id &&
      "$(secret install infrared-platform-tokens backup-secret-access-key)" == ci-backup-secret ]]; then
  ok "the backup bucket's key under backup-access-key-id and backup-secret-access-key, trimmed"
else bad "infrared-platform-tokens' backup-access-key-id or backup-secret-access-key is not the key, trimmed"; fi
# The platform domain's own Cloudflare token (infrared-docs-internal ADR 0063):
# key cloudflare-domain-api-token, trimmed, only when it is set; alone it
# renders the Secret, beside the platform's it adds its key, existingSecret
# renders none; and installation.previews.domainTokenKey, which names it,
# reaches the operator in INFRARED_PREVIEWS.
domain_token=(--set-file "platformTokens.cloudflareDomainApiToken=$out/ci-cloudflare-domain-token")
helm template infrared "$chart" -n infrared "${domain_token[@]}" >"$out/domain-token.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${domain_token[@]}" \
  --set installation.previews.domainTokenKey=cloudflare-domain-api-token >"$out/domain-token-install.yaml"
helm template infrared "$chart" -n infrared "${domain_token[@]}" --set platformTokens.existingSecret=infrared-platform-tokens \
  >"$out/domain-token-existing.yaml"
envs domain-token-install
check install.yaml "no cloudflare-domain-api-token without platformTokens.cloudflareDomainApiToken" '^  cloudflare-domain-api-token: ' 0
check defaults.yaml "the Installation CRD has spec.previews.domainTokenKey" '^                  domainTokenKey:$' 1
# The operator records what a hydration rendered from the edge and the
# previews, so a change of them hydrates the gitops repo again.
check defaults.yaml "the GitopsRepo CRD has status.edgeDigest" '^              edgeDigest:$' 1
check domain-token.yaml "the domain's token alone renders infrared-platform-tokens" '^  name: infrared-platform-tokens$' 1
check domain-token.yaml "...with no cloudflare-api-token" '^  cloudflare-api-token: ' 0
check domain-token-existing.yaml "platformTokens.existingSecret: no infrared-platform-tokens, even with the domain's token" '^  name: infrared-platform-tokens$' 0
check domain-token-install.yaml "beside the platform's, both Cloudflare keys and the bucket's" \
  '^  (cloudflare-api-token|cloudflare-domain-api-token|backup-access-key-id|backup-secret-access-key): ' 4
if [[ "$(secret domain-token infrared-platform-tokens cloudflare-domain-api-token)" == ci-cloudflare-domain-token &&
      "$(secret domain-token-install infrared-platform-tokens cloudflare-domain-api-token)" == ci-cloudflare-domain-token &&
      "$(secret domain-token-install infrared-platform-tokens cloudflare-api-token)" == ci-cloudflare-token ]]; then
  ok "the domain's Cloudflare token under cloudflare-domain-api-token, trimmed, beside the platform's"
else bad "infrared-platform-tokens' cloudflare-domain-api-token is not the domain's token, trimmed, beside the platform's"; fi
has domain-token-install.env "the previews' domainTokenKey reaches the operator, as JSON" \
  'INFRARED_PREVIEWS="{\"domain\":\"preview.example.com\",\"domainTokenKey\":\"cloudflare-domain-api-token\",\"managedRoots\":[],\"signInURL\":\"https://infrared.example.com\"}"'
# The Cloudflare Tunnel a Gateway edge is reached through (infrared-docs-internal
# ADR 0064): installation.tunnel reaches the operator as INFRARED_TUNNEL, as
# JSON, only when set; the tunnel's credentials file is
# cloudflare-tunnel-credentials, byte for byte but for one trailing newline,
# inner whitespace kept; alone it renders the Secret, beside the platform's it
# adds its key, and existingSecret renders none. The refusals are below.
tunnel_id=6ff42ae2-765d-4adf-8112-31c55c1551ef
printf '{"AccountTag":"ci-account","TunnelSecret":"ci-tunnel-secret=","TunnelID":"%s", "Endpoint": ""}\n' "$tunnel_id" \
  >"$out/ci-tunnel-credentials"
printf '{"AccountTag":"ci-account","TunnelSecret":"ci-tunnel-secret=","TunnelID":"%s", "Endpoint": ""}' "$tunnel_id" \
  >"$out/ci-tunnel-credentials-stored"
tunnel_credentials=(--set-file "platformTokens.cloudflareTunnelCredentials=$out/ci-tunnel-credentials")
helm template infrared "$chart" -n infrared "${tunnel_credentials[@]}" >"$out/tunnel-credentials.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${tunnel_credentials[@]}" --set installation.tunnel.id="$tunnel_id" \
  >"$out/tunnel-install.yaml"
helm template infrared "$chart" -n infrared "${tunnel_credentials[@]}" --set platformTokens.existingSecret=infrared-platform-tokens \
  >"$out/tunnel-existing.yaml"
# A credentials key of the install's own, kept in a Secret it makes, as after
# Argo CD adopts the release: the gitops template carries the key.
helm template infrared "$chart" -n infrared --set installation.edge=gateway --set installation.tunnel.id="$tunnel_id" \
  --set installation.tunnel.credentialsKey=tunnel-saas2 --set platformTokens.existingSecret=infrared-platform-tokens >"$out/tunnel-own-key.yaml"
envs tunnel-install
envs tunnel-own-key
check defaults.env "no tunnel by default" '^INFRARED_TUNNEL=' 0
check install.env "no tunnel without installation.tunnel" '^INFRARED_TUNNEL=' 0
has tunnel-install.env "installation.tunnel reaches the operator, as JSON" 'INFRARED_TUNNEL="{\"id\":\"6ff42ae2-765d-4adf-8112-31c55c1551ef\"}"'
has tunnel-own-key.env "a credentials key of the install's own reaches the operator with the tunnel" \
  'INFRARED_TUNNEL="{\"credentialsKey\":\"tunnel-saas2\",\"id\":\"6ff42ae2-765d-4adf-8112-31c55c1551ef\"}"'
check defaults.yaml "the Installation CRD has spec.tunnel" '^              tunnel:$' 1
check defaults.yaml "...whose credentialsKey defaults to cloudflare-tunnel-credentials" '^                    default: cloudflare-tunnel-credentials$' 1
# A tunnel beside the nodes' own ports and Infrared's name kept off the edge
# (infrared-docs-internal ADR 0090): installation.tunnel.mode and .publish, and
# installation.previews.signInPrivate, reach the operator in INFRARED_TUNNEL
# and INFRARED_PREVIEWS as set, and the CRD keeps them (synced from an operator
# that has them), its rule refusing publish without beside. Unset, nothing
# changes: the checks above render without them. The refusals are below.
helm template infrared "$chart" -n infrared --set installation.edge=gateway --set installation.tunnel.id="$tunnel_id" \
  --set installation.tunnel.mode=beside --set installation.tunnel.publish=true \
  --set platformTokens.existingSecret=infrared-platform-tokens >"$out/tunnel-beside.yaml"
helm template infrared "$chart" -n infrared --set installation.edge=gateway --set installation.tunnel.id="$tunnel_id" \
  --set installation.tunnel.mode=only --set platformTokens.existingSecret=infrared-platform-tokens >"$out/tunnel-only.yaml"
helm template infrared "$chart" -n infrared --set installation.edge=gateway \
  --set installation.previews.domain=preview.example.com,installation.previews.signInURL=https://infrared.example.com \
  --set installation.previews.signInPrivate=true >"$out/sign-in-private.yaml"
envs tunnel-beside
envs tunnel-only
envs sign-in-private
has tunnel-beside.env "a tunnel beside the nodes' ports, publishing, reaches the operator with its id" \
  'INFRARED_TUNNEL="{\"id\":\"6ff42ae2-765d-4adf-8112-31c55c1551ef\",\"mode\":\"beside\",\"publish\":true}"'
has tunnel-only.env "mode only reaches the operator as set" \
  'INFRARED_TUNNEL="{\"id\":\"6ff42ae2-765d-4adf-8112-31c55c1551ef\",\"mode\":\"only\"}"'
has sign-in-private.env "the private sign-in reaches the operator in its previews" \
  'INFRARED_PREVIEWS="{\"domain\":\"preview.example.com\",\"signInPrivate\":true,\"signInURL\":\"https://infrared.example.com\"}"'
check defaults.yaml "the Installation CRD has spec.tunnel.mode" 'Mode is how the tunnel stands beside the nodes' 1
check defaults.yaml "...whose rule takes publish with mode beside alone" 'publish takes mode beside' 1
check defaults.yaml "...and spec.previews.signInPrivate" '^                  signInPrivate:$' 1
# The tunnel's hostnames (ADR 0090, workspace TODO 745): the other names a
# record sends to the tunnel, which cloudflared routes one by one, reach the
# operator in INFRARED_TUNNEL as set, beside or behind the tunnel alone, and
# the CRD keeps them as a set of lower-case DNS names, at most 100. Unset,
# nothing changes: the renders above have none. The refusals are below.
helm template infrared "$chart" -n infrared --set installation.edge=gateway --set installation.tunnel.id="$tunnel_id" \
  --set installation.tunnel.mode=beside --set 'installation.tunnel.hostnames={support.darkshift.io,hooks.darkshift.io}' \
  --set platformTokens.existingSecret=infrared-platform-tokens >"$out/tunnel-hostnames.yaml"
helm template infrared "$chart" -n infrared --set installation.edge=gateway --set installation.tunnel.id="$tunnel_id" \
  --set 'installation.tunnel.hostnames={hive.football}' --set platformTokens.existingSecret=infrared-platform-tokens \
  >"$out/tunnel-hostnames-alone.yaml"
envs tunnel-hostnames
envs tunnel-hostnames-alone
has tunnel-hostnames.env "a tunnel's hostnames reach the operator beside the nodes' ports, as listed" \
  'INFRARED_TUNNEL="{\"hostnames\":[\"support.darkshift.io\",\"hooks.darkshift.io\"],\"id\":\"6ff42ae2-765d-4adf-8112-31c55c1551ef\",\"mode\":\"beside\"}"'
has tunnel-hostnames-alone.env "...and behind the tunnel alone" \
  'INFRARED_TUNNEL="{\"hostnames\":[\"hive.football\"],\"id\":\"6ff42ae2-765d-4adf-8112-31c55c1551ef\"}"'
check defaults.yaml "the Installation CRD has spec.tunnel.hostnames" '^                  hostnames:$' 1
hosts_schema="$(yq -N -o json -I0 'select(.kind == "CustomResourceDefinition" and .metadata.name == "installations.infrared.darkshift.io")
  | .spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.tunnel.properties.hostnames
  | {"listType": .["x-kubernetes-list-type"], "maxItems": .maxItems, "items": .items}' "$out/defaults.yaml")"
if [[ "$hosts_schema" == '{"listType":"set","maxItems":100,"items":{"maxLength":253,"pattern":"^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\\.)+[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$","type":"string"}}' ]]; then
  ok "...a set of at most 100 lower-case DNS names with no wildcard"
else bad "...spec.tunnel.hostnames is $hosts_schema"; fi
check install.yaml "no cloudflare-tunnel-credentials without platformTokens.cloudflareTunnelCredentials" '^  cloudflare-tunnel-credentials: ' 0
check tunnel-credentials.yaml "the tunnel's credentials alone render infrared-platform-tokens" '^  name: infrared-platform-tokens$' 1
check tunnel-credentials.yaml "...with no other key" '^  (cloudflare-api-token|cloudflare-domain-api-token|backup-access-key-id|backup-secret-access-key): ' 0
check tunnel-existing.yaml "platformTokens.existingSecret: no infrared-platform-tokens, even with the tunnel's credentials" '^  name: infrared-platform-tokens$' 0
check tunnel-install.yaml "beside the platform's tokens, the tunnel's credentials and the bucket's key" \
  '^  (cloudflare-api-token|cloudflare-tunnel-credentials|backup-access-key-id|backup-secret-access-key): ' 4
secret tunnel-install infrared-platform-tokens cloudflare-tunnel-credentials >"$out/tunnel-stored"
secret tunnel-credentials infrared-platform-tokens cloudflare-tunnel-credentials >"$out/tunnel-stored-alone"
if cmp -s "$out/tunnel-stored" "$out/ci-tunnel-credentials-stored" && cmp -s "$out/tunnel-stored-alone" "$out/ci-tunnel-credentials-stored"; then
  ok "the tunnel's credentials under cloudflare-tunnel-credentials, byte for byte but the trailing newline, inner whitespace kept"
else bad "infrared-platform-tokens' cloudflare-tunnel-credentials is not the credentials file less its trailing newline"; fi
# Every field of installation.previews that values.yaml documents, set at once
# in one values file: the schema takes them all, and the operator gets them
# whole in INFRARED_PREVIEWS.
if helm template infrared "$chart" -n infrared -f "$chart/ci/previews-values.yaml" >"$out/previews.yaml" 2>"$out/previews.err"; then
  ok "a values file setting every documented field of installation.previews renders"
  envs previews
  has previews.env "every field of installation.previews reaches the operator, as JSON" \
    'INFRARED_PREVIEWS="{\"acmeEmail\":\"alerts@example.com\",\"cloudflareTokenKey\":\"cloudflare-api-token\",\"cloudflareTokenSecret\":\"infrared-platform-tokens\",\"customHostnames\":true,\"domain\":\"tenants.example.net\",\"domainTokenKey\":\"cloudflare-domain-api-token\",\"ingressHost\":\"edge.tenants.example.net\",\"ingressIP\":\"203.0.113.7\",\"managedRoots\":[\"example.com\"],\"orgLabelPacksMax\":90,\"orgLabels\":true,\"signInPrivate\":true,\"signInURL\":\"https://infrared.example.com\"}"'
else
  cat "$out/previews.err"; bad "a values file setting every documented field of installation.previews renders"
fi
# The stores, the backup bucket and the components left out: none by default,
# each handed to the operator for the gitops template from the install's values,
# and still handed on once the template's Application carries them.
check defaults.env "no stores, backup bucket or components left out by default" '^INFRARED_(STORES|BACKUP|DISABLED_COMPONENTS)=' 0
for f in install stores-adopted; do
  has "$f.env" "$f: the stores on" 'INFRARED_STORES="true"'
  has "$f.env" "$f: the backup bucket, as JSON" \
    'INFRARED_BACKUP="{\"bucket\":\"ci-backup\",\"endpoint\":\"https://backup.example.com\",\"region\":\"us-east-1\"}"'
  has "$f.env" "$f: the components left out, as JSON, Substrate's test actors among them by default" \
    'INFRARED_DISABLED_COMPONENTS="[\"infisical\",\"substrate-test-actors\"]"'
done
# The stores on one node: handed on only when asked for, and only with the
# stores, at install and after adoption alike; every other render hands on
# nothing, so a cluster that never sets it renders as before.
check defaults.env "the stores spread over the nodes by default" '^INFRARED_STORES_SINGLE_NODE=' 0
check install.env "the stores spread over the nodes unless singleNode is set" '^INFRARED_STORES_SINGLE_NODE=' 0
for f in single-node single-node-adopted; do
  has "$f.env" "$f: the stores on" 'INFRARED_STORES="true"'
  has "$f.env" "$f: the stores on the cluster's one node" 'INFRARED_STORES_SINGLE_NODE="true"'
done
check single-node-no-stores.env "stores.singleNode without the stores hands on nothing" '^INFRARED_STORES(_SINGLE_NODE)?=' 0
# A Change follows its hydration's repo only when asked for: off, the operator
# gets nothing and leaves the Change where it opened.
check defaults.env "a Change stays on the repo it opened on by default" '^INFRARED_MOVE_ISSUE_TO_HYDRATED_REPO=' 0
has move-issues.env "a Change follows the repo its hydration names" 'INFRARED_MOVE_ISSUE_TO_HYDRATED_REPO="true"'
# Security evidence: nothing by default; on, the switch and each image given; the images
# alone hand on nothing.
check defaults.env "no security evidence by default" '^INFRARED_(SECURITY_EVIDENCE|SYFT_IMAGE|GRYPE_IMAGE|COSIGN_IMAGE)=' 0
has security-evidence.env "security evidence on" 'INFRARED_SECURITY_EVIDENCE="true"'
has security-evidence.env "Syft's image as given" 'INFRARED_SYFT_IMAGE="registry.example.org/anchore/syft:v1.56.0-debug@sha256:1111111111111111111111111111111111111111111111111111111111111111"'
has security-evidence.env "Grype's image as given" 'INFRARED_GRYPE_IMAGE="registry.example.org/anchore/grype:v0.121.1-debug@sha256:2222222222222222222222222222222222222222222222222222222222222222"'
has security-evidence.env "cosign's image as given" 'INFRARED_COSIGN_IMAGE="registry.example.org/sigstore/cosign:v3.1.4-dev@sha256:3333333333333333333333333333333333333333333333333333333333333333"'
check security-evidence-off.env "the producers' images without enabled hand on nothing" '^INFRARED_(SECURITY_EVIDENCE|SYFT_IMAGE|GRYPE_IMAGE|COSIGN_IMAGE)=' 0
# The platform's own images (security.evidence.platform, ADR 0093 D1): off by default; on with
# enabled, "true" for the operator and the API alike; enabled alone, or the platform's switch
# alone, hands on nothing of it.
check defaults.env "no platform evidence by default" '^INFRARED_SECURITY_EVIDENCE_PLATFORM=' 0
has security-evidence.env "the platform's evidence on, for the operator and the API" 'INFRARED_SECURITY_EVIDENCE_PLATFORM="true"' 2
check security-evidence-no-platform.env "security evidence alone turns no platform evidence on" '^INFRARED_SECURITY_EVIDENCE_PLATFORM=' 0
has security-evidence-no-platform.env "security evidence alone is still on, for the operator" 'INFRARED_SECURITY_EVIDENCE="true"'
check security-evidence-platform-alone.env "the platform's switch without enabled hands on nothing" '^INFRARED_SECURITY_EVIDENCE(_PLATFORM)?=' 0
# Another attempt at an image's evidence Job (security.evidence.retry, infrared-operator#212): off by
# default; on with enabled, "true" for the operator alone; enabled alone, or the retry's switch alone,
# hands on nothing of it.
check defaults.env "no evidence retry by default" '^INFRARED_SECURITY_EVIDENCE_RETRY=' 0
has security-evidence.env "the evidence retry on, for the operator alone" 'INFRARED_SECURITY_EVIDENCE_RETRY="true"'
check security-evidence-no-platform.env "security evidence alone turns no retry on" '^INFRARED_SECURITY_EVIDENCE_RETRY=' 0
check security-evidence-retry-alone.env "the retry's switch without enabled hands on nothing" '^INFRARED_SECURITY_EVIDENCE(_RETRY)?=' 0
# Grype's database from a copy in the install's registry (security.evidence.grypeCopy): off by default;
# on with enabled, "true" for the operator alone; enabled alone, or the copy's switch alone, hands on
# nothing of it.
check defaults.env "no copy of Grype's database by default" '^INFRARED_SECURITY_EVIDENCE_GRYPE_COPY=' 0
has security-evidence.env "the copy of Grype's database on, for the operator alone" 'INFRARED_SECURITY_EVIDENCE_GRYPE_COPY="true"'
check security-evidence-no-platform.env "security evidence alone turns no copy on" '^INFRARED_SECURITY_EVIDENCE_GRYPE_COPY=' 0
check security-evidence-grype-copy-alone.env "the copy's switch without enabled hands on nothing" '^INFRARED_SECURITY_EVIDENCE(_GRYPE_COPY)?=' 0
# Agent steps as Agent Substrate actors (runner.actors, ADR 0089): the operator's
# value, whose hosts are the runners' egress hosts unless named, and the router's
# pod certificate and trust bundle, mounted only then.
has actors.env "runner.actors on: INFRARED_AGENT_ACTORS, its hosts the runners' egress hosts" \
  'INFRARED_AGENT_ACTORS="{\"agentImage\":\"\",\"cpu\":\"\",\"dryRun\":false,\"enabled\":true,\"hosts\":[\"proxy.golang.org\",\"sum.golang.org\",\"registry.npmjs.org\",\"pypi.org\",\"files.pythonhosted.org\"],\"memory\":\"\",\"workers\":4}"'
has actors-hosts.env "runner.actors with its own hosts and an agent image: both as given" \
  'INFRARED_AGENT_ACTORS="{\"agentImage\":\"registry.example.com/infrared-runner:v1-agent@sha256:0000000000000000000000000000000000000000000000000000000000000041\",\"cpu\":\"\",\"dryRun\":false,\"enabled\":true,\"hosts\":[\"proxy.golang.org\"],\"memory\":\"\",\"workers\":4}"'
check actors.yaml "runner.actors on: the operator's pod certificate from the pod identity signer" 'signerName: podidentity\.podcert\.ate\.dev/identity$' 1
check actors.yaml "runner.actors on: the router's trust bundle from the servicedns signer" 'signerName: servicedns\.podcert\.ate\.dev/identity$' 1
check actors.yaml "runner.actors on: both mounted at /run/substrate-router" 'mountPath: /run/substrate-router$' 1
has actors-elastic.env "runner.actors elastic: its floor and ceiling handed on, and nothing of them when left out" \
  'INFRARED_AGENT_ACTORS="{\"agentImage\":\"\",\"cpu\":\"\",\"dryRun\":false,\"enabled\":true,\"hosts\":[\"proxy.golang.org\",\"sum.golang.org\",\"registry.npmjs.org\",\"pypi.org\",\"files.pythonhosted.org\"],\"maxWorkers\":10,\"memory\":\"\",\"minWorkers\":1,\"workers\":4}"'
for bad_pool in "--set runner.actors.minWorkers=2" "--set runner.actors.minWorkers=5 --set runner.actors.maxWorkers=4" \
    "--set runner.actors.maxWorkers=65"; do
  # shellcheck disable=SC2086 # the flags are meant to split
  if helm template infrared "$chart" -n infrared --set runner.actors.enabled=true $bad_pool >/dev/null 2>&1; then
    bad "runner.actors took $bad_pool"
  else ok "runner.actors refuses $bad_pool"; fi
done
check defaults.env "runner.actors off: no INFRARED_AGENT_ACTORS" '^INFRARED_AGENT_ACTORS=' 0
check defaults.yaml "runner.actors off: no pod certificate and no router volume" 'podcert\.ate\.dev|substrate-router' 0
# Bedrock only when asked for: off, the operator gets nothing and every org stays on the
# Anthropic API whatever its spec.modelProvider says.
check defaults.env "agent steps on the Anthropic API by default" '^INFRARED_BEDROCK=' 0
check install.env "agent steps on the Anthropic API unless runner.bedrock.enabled is set" '^INFRARED_BEDROCK=' 0
has bedrock.env "agent steps on Bedrock for the orgs that ask" 'INFRARED_BEDROCK="true"'
# Federation only when asked for, and with the install's Anthropic organization: off, the
# operator gets neither and every org stays on its key whatever its spec.modelProvider says.
check defaults.env "agent steps on each org's key by default" '^INFRARED_ANTHROPIC_(FEDERATION|ORGANIZATION_ID)=' 0
check install.env "agent steps on each org's key unless runner.anthropicFederation.enabled is set" '^INFRARED_ANTHROPIC_(FEDERATION|ORGANIZATION_ID)=' 0
check bedrock.env "Bedrock alone turns no federation on" '^INFRARED_ANTHROPIC_' 0
has anthropic-federation.env "agent steps by federation for the orgs that ask" 'INFRARED_ANTHROPIC_FEDERATION="true"'
has anthropic-federation.env "federation in the install's Anthropic organization, to the operator and the API" 'INFRARED_ANTHROPIC_ORGANIZATION_ID="8a3c0f0e-1d2b-4c5d-9e6f-7a8b9c0d1e2f"' 2
# The API trades a federated org's token for its story, merge and logo suggestions (ADR 0106, F8 as amended): a token
# of infrared-model alone, by name, and the ServiceAccount made where the operator has not; nothing of it when off.
fed_api_rules="$(yq -N -r 'select(.kind == "ClusterRole" and .metadata.name == "infrared-api") | [.rules[] | select(.resources[] | test("^serviceaccounts")) | (.resources | join(",")) + ":" + ((.resourceNames // []) | join(",")) + ":" + (.verbs | join(","))] | join(" ")' "$out/anthropic-federation.yaml" | { grep -v '^$' || true; })"
if [[ "$fed_api_rules" == "serviceaccounts/token:infrared-model:create serviceaccounts::create" ]]; then
  ok "federation on: the API creates infrared-model's token alone, and the ServiceAccount"
else bad "federation on: the API's ServiceAccount rules are '$fed_api_rules'"; fi
if [[ -z "$(yq -N -r 'select(.kind == "ClusterRole" and .metadata.name == "infrared-api") | .rules[] | select(.resources[] | test("^serviceaccounts")) | .verbs[]' "$out/defaults.yaml" | { grep -v '^$' || true; })" ]]; then
  ok "federation off: the API touches no ServiceAccount"
else bad "federation off: the API's ClusterRole has ServiceAccount rules"; fi
helm template infrared "$chart" -n infrared --set runner.anthropicFederation.organizationID=8a3c0f0e >"$out/anthropic-federation-off.yaml"
check anthropic-federation-off.yaml "an organization alone turns no federation on" 'INFRARED_ANTHROPIC_' 0
check defaults.env "no external zones by default" '^INFRARED_EXTERNAL_ZONES=' 0
has external-zones.env "a platform Product may have an external zone" 'INFRARED_EXTERNAL_ZONES="true"'
check defaults.env "every screenshot kept as taken by default" '^INFRARED_PREVIEW_FALLBACK=' 0
has preview-fallback.env "a poor preview becomes a card" 'INFRARED_PREVIEW_FALLBACK="true"'
check defaults.env "a plan's follow-ups are not filed by default" '^INFRARED_FOLLOW_UPS=' 0
check install.env "a plan's follow-ups are not filed unless followUps is set" '^INFRARED_FOLLOW_UPS=' 0
has follow-ups.env "a plan's follow-ups are filed and started" 'INFRARED_FOLLOW_UPS="true"'
check defaults.env "a step reads its own Product alone by default" '^INFRARED_READ_ORG_REPOS=' 0
check install.env "a step reads its own Product alone unless readOrgRepos is set" '^INFRARED_READ_ORG_REPOS=' 0
check follow-ups.env "filing follow-ups does not let a step read other Products" '^INFRARED_READ_ORG_REPOS=' 0
has read-org-repos.env "a plan and a build read the org's other Products" 'INFRARED_READ_ORG_REPOS="true"'
check defaults.env "no waiting run is cancelled by a newer one by default" '^INFRARED_SUPERSEDE_WAITING_RUNS=' 0
check install.env "no waiting run is cancelled unless supersedeWaitingRuns is set" '^INFRARED_SUPERSEDE_WAITING_RUNS=' 0
check agent-issues-skip-triage.env "skipping triage does not cancel waiting runs" '^INFRARED_SUPERSEDE_WAITING_RUNS=' 0
has supersede-waiting-runs.env "a waiting run is cancelled once a newer one takes its place" 'INFRARED_SUPERSEDE_WAITING_RUNS="true"'
check defaults.env "every triage waits for a person by default" '^INFRARED_AGENT_ISSUES_SKIP_TRIAGE=' 0
check install.env "every triage waits for a person unless agentIssuesSkipTriage is set" '^INFRARED_AGENT_ISSUES_SKIP_TRIAGE=' 0
check supersede-waiting-runs.env "cancelling waiting runs does not skip triage" '^INFRARED_AGENT_ISSUES_SKIP_TRIAGE=' 0
has agent-issues-skip-triage.env "a small issue the agent filed passes triage by itself" 'INFRARED_AGENT_ISSUES_SKIP_TRIAGE="true"'
# The operator stops at start on any value but "true" or empty, so the agent gate is never rendered off.
check defaults.env "every human step that names an agent waits for a person by default" '^INFRARED_AGENT_GATE=' 0
check install.env "every human step that names an agent waits for a person unless agentGate is set" '^INFRARED_AGENT_GATE=' 0
check agent-issues-skip-triage.env "skipping triage does not let an agent stand in for a person" '^INFRARED_AGENT_GATE=' 0
check agent-gate.env "the agent gate does not skip triage" '^INFRARED_AGENT_ISSUES_SKIP_TRIAGE=' 0
has agent-gate.env "an agent's APPROVED may stand in for a person where the step's gate is off" 'INFRARED_AGENT_GATE="true"'
# The pass without review (TODO 1200): rendered only when true, and the operator stops at start
# on any value but "true" or empty, so it is never rendered off.
check defaults.env "every work gate that is on waits for a person by default" '^INFRARED_APPROVE_WITHOUT_REVIEW=' 0
check install.env "every work gate that is on waits for a person unless approveWithoutReview is set" '^INFRARED_APPROVE_WITHOUT_REVIEW=' 0
check agent-gate.env "the agent gate passes no work gate without review" '^INFRARED_APPROVE_WITHOUT_REVIEW=' 0
check approve-without-review.env "passing a work gate without review does not turn the agent gate on" '^INFRARED_AGENT_GATE=' 0
has approve-without-review.env "a Product's work gate may pass without review where the Product asks for it" 'INFRARED_APPROVE_WITHOUT_REVIEW="true"'
check approve-without-review.yaml "operator.approveWithoutReview: on the operator alone" '^ +- name: INFRARED_APPROVE_WITHOUT_REVIEW$' 1
# Valkey, the API's shared cache (cache.valkey.enabled, ADR 0122): nothing by default; on, "true" for
# the operator alone, which hands it to the gitops template, and nothing else rendered. The operator
# stops at start on any value but "true" or empty, so it is never rendered off.
check defaults.env "no shared cache by default" '^INFRARED_CACHE_VALKEY=' 0
check install.env "no shared cache unless cache.valkey.enabled is set" '^INFRARED_CACHE_VALKEY=' 0
check agent-gate.env "another operator switch turns no shared cache on" '^INFRARED_CACHE_VALKEY=' 0
has valkey.env "Valkey, the API's shared cache, handed to the operator for the gitops template" 'INFRARED_CACHE_VALKEY="true"'
check valkey.yaml "cache.valkey.enabled: on the operator alone" '^ +- name: INFRARED_CACHE_VALKEY$' 1
# render_objects <render>: each object of it as kind and namespace/name, sorted.
render_objects() { yq -N -r '.kind + " " + (.metadata.namespace // "-") + "/" + .metadata.name' "$out/$1.yaml" | { grep -v '^ -/$' || true; } | sort; }
# operator_env <render>: the operator Deployment's environment, one entry per line, as JSON.
operator_env() {
  yq -o=json -I=0 'select(.kind == "Deployment" and .metadata.name == "infrared-operator") | .spec.template.spec.containers[].env[]' "$out/$1.yaml"
}
if diff <(operator_env valkey | grep -v -- '"INFRARED_CACHE_VALKEY"') <(operator_env defaults) >/dev/null \
    && diff <(render_objects valkey) <(render_objects defaults) >/dev/null; then
  ok "cache.valkey.enabled changes the operator's environment by its one variable, and renders no object of its own"
else bad "cache.valkey.enabled changes more than the operator's INFRARED_CACHE_VALKEY"; fi
# Private Go modules for Products on Gitea (operator.giteaGoModules, TODO 1489): nothing by default; on, "true" for
# the operator alone, and nothing else rendered. The operator stops at start on any value but "true" or empty.
check defaults.env "no Gitea Go module binding by default" '^INFRARED_GITEA_GO_MODULES=' 0
check install.env "no Gitea Go module binding unless operator.giteaGoModules is set" '^INFRARED_GITEA_GO_MODULES=' 0
check agent-gate.env "another operator switch turns no Gitea Go module binding on" '^INFRARED_GITEA_GO_MODULES=' 0
has gitea-go-modules.env "operator.giteaGoModules handed to the operator" 'INFRARED_GITEA_GO_MODULES="true"'
check gitea-go-modules.yaml "operator.giteaGoModules: on the operator alone" '^ +- name: INFRARED_GITEA_GO_MODULES$' 1
if diff <(operator_env gitea-go-modules | grep -v -- '"INFRARED_GITEA_GO_MODULES"') <(operator_env defaults) >/dev/null \
    && diff <(render_objects gitea-go-modules) <(render_objects defaults) >/dev/null; then
  ok "operator.giteaGoModules changes the operator's environment by its one variable, and renders no object of its own"
else bad "operator.giteaGoModules changes more than the operator's INFRARED_GITEA_GO_MODULES"; fi
check defaults.env "a summary keeps the closing scene it was made with by default" '^INFRARED_SUMMARY_VIDEO_LIVE_SCENE=' 0
has live-scene.env "a summary's closing scene follows its deployment" 'INFRARED_SUMMARY_VIDEO_LIVE_SCENE="true"'
check live-scene-no-videos.env "no closing scene without summary videos" '^INFRARED_SUMMARY_VIDEO_LIVE_SCENE=' 0
check defaults.env "summary videos have no pictures by default" '^INFRARED_SUMMARY_VIDEO_ILLUSTRATIONS=' 0
has illustrations.env "a summary video's list scenes may open on a picture" 'INFRARED_SUMMARY_VIDEO_ILLUSTRATIONS="true"'
check illustrations-no-videos.env "no pictures without summary videos" '^INFRARED_SUMMARY_VIDEO_ILLUSTRATIONS=' 0
# One path per org and kind, and the storage policies (ADR 0087): handed on only
# when asked for and only with the stores; every other render hands on
# nothing, so a cluster that never sets them renders as before.
for f in defaults install single-node; do
  check "$f.env" "$f: the stores keep today's paths and no storage policy" '^INFRARED_STORES_(ORG_LAYOUT|POLICIES)=' 0
done
has storage-layout.env "storage-layout: one path per org and kind in every store" 'INFRARED_STORES_ORG_LAYOUT="true"'
has storage-layout.env "storage-layout: the storage policies, applied by the stores" 'INFRARED_STORES_POLICIES="true"'
check storage-layout.env "storage-layout: no window named, the move's window as soon as its copy is current" '^INFRARED_STORES_ORG_LAYOUT_WINDOW=' 0
has storage-layout-window.env "storage-layout: the window the install names, handed on as it is" 'INFRARED_STORES_ORG_LAYOUT_WINDOW="2026-11-20T03:00:00Z"'
check storage-layout-window-off.env "a window without the layout hands on nothing" '^INFRARED_STORES_ORG_LAYOUT(_WINDOW)?=' 0
check storage-layout-no-stores.env "the layout and the policies without the stores hand on nothing" '^INFRARED_STORES(_ORG_LAYOUT|_POLICIES)?=' 0
# Where the API keeps its videos and pictures (summaryvideo.store, ADR 0087 D4
# and D7): volume by default, as before, the volume read-write; both hands the
# API the store, the bucket and the two identities' keys, each optional, and
# the operator the store, for the gitops template; objectStore the same, with
# the volume mounted read-only and its claim kept, and the API on its node.
check defaults.yaml "the API keeps its media on its own volume by default: no media store, bucket or key" 'INFRARED_(MEDIA_STORE|MEDIA_S3_|STORAGE_READER_S3_)' 0
media_obj() { # media_obj <render> <volumes|volumeMounts>: the API's media volume or its mount, as JSON
  local path=".spec.template.spec.volumes[]"
  [[ "$2" == volumeMounts ]] && path=".spec.template.spec.containers[0].volumeMounts[]"
  yq -o=json -I=0 "select(.kind == \"Deployment\" and .metadata.name == \"infrared-api\") | $path | select(.name == \"media\")" "$out/$1.yaml"
}
media_env() { # media_env <render> <component>: the media store's settings that Deployment gets, one a line
  yq -r "select(.kind == \"Deployment\" and .metadata.name == \"infrared-$2\") | .spec.template.spec.containers[0].env[]
    | select(.name | test(\"^INFRARED_(MEDIA_STORE|MEDIA_S3_|STORAGE_READER_S3_)\"))
    | .name + \"=\" + (.value // (.valueFrom.secretKeyRef | .name + \"/\" + .key + \" optional=\" + ((.optional // false) | tostring)))" "$out/$1.yaml"
}
want_media_env="INFRARED_MEDIA_STORE=both
INFRARED_MEDIA_S3_ENDPOINT=http://seaweedfs-s3.stores.svc:8333
INFRARED_MEDIA_S3_BUCKET=media
INFRARED_MEDIA_S3_ACCESS_KEY_ID=infrared-media-s3/AWS_ACCESS_KEY_ID optional=true
INFRARED_MEDIA_S3_SECRET_ACCESS_KEY=infrared-media-s3/AWS_SECRET_ACCESS_KEY optional=true
INFRARED_STORAGE_READER_S3_ACCESS_KEY_ID=infrared-storage-reader-s3/AWS_ACCESS_KEY_ID optional=true
INFRARED_STORAGE_READER_S3_SECRET_ACCESS_KEY=infrared-storage-reader-s3/AWS_SECRET_ACCESS_KEY optional=true"
if [[ "$(media_env media-both api)" == "$want_media_env" ]] \
  && [[ "$(media_env media-object-store api)" == "${want_media_env/STORE=both/STORE=objectStore}" ]] \
  && [[ "$(media_env media-both operator)" == "INFRARED_MEDIA_STORE=both" ]] \
  && [[ "$(media_env media-object-store operator)" == "INFRARED_MEDIA_STORE=objectStore" ]] \
  && [[ -z "$(media_env defaults api)$(media_env defaults operator)" ]]; then
  ok "both and objectStore hand the API the store, the bucket and the identities' keys, each optional, and the operator the store"
else bad "the media store's settings: both's API $(media_env media-both api | tr '\n' ' '), its operator $(media_env media-both operator)"; fi
# storage-reader's key, for the storage views' figures by org and their
# listings where the filer refuses the API: whenever the stores are on, with
# the media on the API's volume too, optional; never without the stores.
want_reader_env="INFRARED_STORAGE_READER_S3_ACCESS_KEY_ID=infrared-storage-reader-s3/AWS_ACCESS_KEY_ID optional=true
INFRARED_STORAGE_READER_S3_SECRET_ACCESS_KEY=infrared-storage-reader-s3/AWS_SECRET_ACCESS_KEY optional=true"
if [[ "$(media_env install api)" == "$want_reader_env" ]] && [[ "$(media_env storage-layout api)" == "$want_reader_env" ]] \
  && [[ "$(media_env single-node api)" == "$want_reader_env" ]] \
  && [[ -z "$(media_env storage-layout-no-stores api)$(media_env single-node-no-stores api)$(media_env install operator)" ]]; then
  ok "with the stores on, the API gets storage-reader's key, optional, wherever its media are; without them, none"
else bad "storage-reader's key: install's API $(media_env install api | tr '\n' ' '), storage-layout's $(media_env storage-layout api | tr '\n' ' ')"; fi
media_rw='{"mountPath":"/var/lib/infrared/media","name":"media"}'
if [[ "$(media_obj defaults volumeMounts)" == "$media_rw" ]] && [[ "$(media_obj media-both volumeMounts)" == "$media_rw" ]] \
  && [[ "$(media_obj media-object-store volumeMounts)" == '{"mountPath":"/var/lib/infrared/media","name":"media","readOnly":true}' ]] \
  && [[ "$(media_obj media-object-store volumes)" == "$(media_obj defaults volumes)" ]]; then
  ok "the media volume read-write under volume and both, and under objectStore still mounted, read-only"
else bad "the media volume's mounts: volume $(media_obj defaults volumeMounts), both $(media_obj media-both volumeMounts), objectStore $(media_obj media-object-store volumeMounts)"; fi
for f in media-both media-object-store; do
  check "$f.yaml" "$f: the media volume's claim stays" '^  name: infrared-media$' 1
  check "$f.yaml" "$f: the API stays on the volume's node, the claim being ReadWriteOnce" '^            topologyKey: kubernetes\.io/hostname$' 1
done
if [[ "$(yq -r 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "infrared-media") | .metadata.annotations["helm.sh/resource-policy"]' "$out/media-object-store.yaml")" == keep ]]; then
  ok "objectStore: the volume's claim is kept until a person deletes it"
else bad "objectStore: the volume's claim is not kept"; fi
# summaryvideo.storage.mount false: with no volume of its own nothing holds the API to one
# node, so a rollout's new pod takes any node with room before the old one stops. The bucket
# and its keys are the same, and the claim stays.
if [[ -z "$(media_obj media-unmounted volumes)$(media_obj media-unmounted volumeMounts)" ]] \
  && [[ -n "$(media_env media-unmounted api)" ]] \
  && [[ "$(media_env media-unmounted api)" == "$(media_env media-object-store api)" ]]; then
  ok "storage.mount false: the API has no media volume, and the same bucket and keys"
else bad "storage.mount false: volume $(media_obj media-unmounted volumes), mount $(media_obj media-unmounted volumeMounts), settings $(media_env media-unmounted api | tr '\n' ' ')"; fi
check media-unmounted.env "storage.mount false: the API is told of no media folder" '^INFRARED_MEDIA_DIR=' 0
check media-unmounted.yaml "storage.mount false: the API is placed anywhere" '^            topologyKey: kubernetes\.io/hostname$' 0
check media-unmounted.yaml "storage.mount false: the API rolls with no pod down" '^      maxUnavailable: 0$' 1
check media-unmounted.yaml "storage.mount false: the media volume's claim stays" '^  name: infrared-media$' 1
# stores.objectStore.provider: the API and the operator get the provider and the two
# buckets, and nothing of the store in the cluster: no endpoint, no key, no media volume.
store_env() { # store_env <render> <component>: what that Deployment is told of the object store, one a line
  yq -r "select(.kind == \"Deployment\" and .metadata.name == \"infrared-$2\") | .spec.template.spec.containers[0].env[]
    | select(.name | test(\"^INFRARED_(OBJECT_STORE_|MEDIA_|REGISTRY_BUCKET|STORAGE_READER_)\")) | .name + \"=\" + (.value // \"a Secret\")" "$out/$1.yaml"
}
if [[ "$(store_env gcs-object-store api)" == "INFRARED_MEDIA_STORE=objectStore
INFRARED_OBJECT_STORE_PROVIDER=gcs
INFRARED_MEDIA_BUCKET=acme-infrared-media
INFRARED_REGISTRY_BUCKET=acme-infrared-registry" ]] \
  && [[ "$(store_env gcs-object-store operator)" == "INFRARED_OBJECT_STORE_PROVIDER=gcs
INFRARED_OBJECT_STORE_BUCKET_REGISTRY=acme-infrared-registry
INFRARED_OBJECT_STORE_BUCKET_MEDIA=acme-infrared-media
INFRARED_MEDIA_STORE=objectStore" ]]; then
  ok "objectStore gcs: the API and the operator get the provider and both buckets, no endpoint and no key"
else bad "objectStore gcs: the API gets $(store_env gcs-object-store api | tr '\n' ' '), the operator $(store_env gcs-object-store operator | tr '\n' ' ')"; fi
check gcs-object-store.yaml "objectStore gcs: nothing names the store in the cluster, its Secrets or an S3 key" 'seaweedfs|infrared-media-s3|infrared-storage-reader-s3|AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)' 0
check gcs-object-store.yaml "objectStore gcs: no media volume, no claim of one, and the API on any node" '^  name: infrared-media$|^            topologyKey: kubernetes\.io/hostname$|INFRARED_MEDIA_DIR' 0
check defaults.yaml "no object store outside the cluster by default" 'INFRARED_(OBJECT_STORE_|MEDIA_BUCKET|REGISTRY_BUCKET)' 0
check media-object-store.yaml "the stores' own bucket media is no object store outside the cluster" 'INFRARED_(OBJECT_STORE_|MEDIA_BUCKET|REGISTRY_BUCKET)' 0
if [[ "$(yq -o=json -I=0 'select(.kind == "Job" and .metadata.name == "infrared-restore") | .spec.template.spec
    | [(.initContainers // [] | length), [.volumes[].name], [.containers[0].volumeMounts[].name], [.containers[0].env[] | select(.name == "INFRARED_OBJECT_STORE_PROVIDER") | .value]]' \
    "$out/gcs-object-store-restore.yaml" | grep -vx '\[\]')" == '[0,["identity","tmp"],["identity","tmp"],["gcs"]]' ]]; then
  ok "objectStore gcs: a restore has no Postgres sidecar and no volume for its dumps, and knows the provider"
else bad "objectStore gcs: the restore's Job still waits for a Postgres, or is not told the provider"; fi
has defaults.env "a request the policy forbids ends Declined by default" 'INFRARED_DECLINED_OUTCOMES="true"'
check declined-outcomes.env "DECLINE handled as BLOCK with declinedOutcomes false" '^INFRARED_DECLINED_OUTCOMES=' 0
has defaults.env "a dead-lettered run nobody retried expires by default" 'INFRARED_DEAD_LETTER_EXPIRY="true"'
has install.env "a dead-lettered run expires on an install that says nothing about it" 'INFRARED_DEAD_LETTER_EXPIRY="true"'
check dead-letter-expiry-off.env "a dead-lettered run waits for ever with deadLetterExpiry false" '^INFRARED_DEAD_LETTER_EXPIRY=' 0
# Support desks only when asked for: off, the operator answers none, so a support run
# fails before its step and the Installation's condition SupportDesk stays False.
check defaults.env "the operator answers no support desk by default" '^INFRARED_SUPPORT_DESK=' 0
has support-desk.env "the operator answers orgs' support desks when asked" 'INFRARED_SUPPORT_DESK="true"'
# Research only when asked: off, a research run fails before its step and the Installation's
# condition SupportResearch stays False; on, beside the desks it needs.
check defaults.env "the operator researches no support conversation by default" '^INFRARED_SUPPORT_RESEARCH=' 0
check support-desk.env "the desks alone research nothing" '^INFRARED_SUPPORT_RESEARCH=' 0
has support-research.env "the operator researches support conversations when asked" 'INFRARED_SUPPORT_RESEARCH="true"'
has support-research.env "research keeps the desks it posts in" 'INFRARED_SUPPORT_DESK="true"'
check defaults.env "the operator asks research for no plan by default" '^INFRARED_SUPPORT_FIXES=' 0
check support-research.env "research alone asks for no plan" '^INFRARED_SUPPORT_FIXES=' 0
has support-fixes.env "the operator asks research for a typed plan when asked" 'INFRARED_SUPPORT_FIXES="true"'
has support-fixes.env "the plan keeps the research it rides on" 'INFRARED_SUPPORT_RESEARCH="true"'
check support-research.env "research alone resolves no conversation" '^INFRARED_SUPPORT_SETTLE=' 0
has support-settle.env "the operator resolves a settled conversation when asked" 'INFRARED_SUPPORT_SETTLE="true"'
check defaults.env "the metrics store keeps the template's own size by default" '^INFRARED_METRICS_STORAGE=' 0
has metrics-storage.env "the metrics store's size reaches the operator" 'INFRARED_METRICS_STORAGE="40Gi"'
# Install telemetry (ADR 0069): the seed reaches the operator only when set, the
# Product the install's own Incidents open on reaches the API only when set, and
# the plane the API registers with is the home at the plane's own name unless the
# install names another, a trailing slash trimmed, or none, when the API's own
# default is the same address.
check defaults.env "no telemetry seed by default" '^INFRARED_TELEMETRY_(URL|PLATFORM)=' 0
has telemetry.env "the seed's write path reaches the operator" 'INFRARED_TELEMETRY_URL="https://infrared.example.com/api/v1/telemetry/write"'
has telemetry.env "the seed's platform reaches the operator" 'INFRARED_TELEMETRY_PLATFORM="demo-mac"'
check defaults.env "no platform Product by default: an install-wide Incident" '^INFRARED_PLATFORM_PRODUCT=' 0
has telemetry.env "the platform Product reaches the API" 'INFRARED_PLATFORM_PRODUCT="infrared-platform"'
has defaults.env "the API registers with the home's plane by default, at its own name" 'INFRARED_TELEMETRY_PLANE="https://telemetry.darkshift.io"'
check defaults.env "the home's old public name is no default" 'infrared\.internal\.darkshift\.io' 0
has telemetry.env "a plane of the install's own, its trailing slash trimmed" 'INFRARED_TELEMETRY_PLANE="https://plane.example.com"'
check no-plane.env "no plane: none is handed to the API, whose own default is the same address" '^INFRARED_TELEMETRY_PLANE=' 0
check defaults.yaml "the platform Product and the plane are the API's alone" '^            - name: INFRARED_(PLATFORM_PRODUCT|TELEMETRY_PLANE)$' 1
# The callers' own names (workspace TODO 745): a plane of record's public write
# address and the callers' address reach the API alone, each only when set, a
# trailing slash trimmed.
check defaults.env "no public write address and no callers' address by default" '^INFRARED_(TELEMETRY_PUBLIC_URL|CALLERS_URL)=' 0
has defaults.env "the plane registers at most 1000 installs by default" 'INFRARED_TELEMETRY_INSTALLS_MAX="1000"'
has callers.env "an install's own cap on registered installs reaches the API" 'INFRARED_TELEMETRY_INSTALLS_MAX="250"'
check no-plane.env "installsMax 0: no cap handed to the API, whose own default is the same" '^INFRARED_TELEMETRY_INSTALLS_MAX=' 0
has callers.env "the public write address reaches the API, its trailing slash trimmed" 'INFRARED_TELEMETRY_PUBLIC_URL="https://telemetry.example.com"'
has callers.env "the callers' address reaches the API, its trailing slash trimmed" 'INFRARED_CALLERS_URL="https://hooks.example.com"'
check callers.yaml "the public write address and the callers' address are the API's alone" \
  '^            - name: INFRARED_(TELEMETRY_PUBLIC_URL|CALLERS_URL)$' 2
# The API deletes two Secrets by name and nothing else: the install's telemetry
# token on PUT /v1/telemetry, and an org's stored key model-provider-anthropic on
# remove-org-model-provider-key (ADR 0106 F11).
api_secret_rules="$(yq -N -r 'select(.kind == "ClusterRole" and .metadata.name == "infrared-api") | [.rules[] | select((.resources | join(",")) == "secrets") | ((.resourceNames // []) | join(",")) + ":" + (.verbs | join(","))] | join(" ")' "$out/defaults.yaml" | { grep -v '^$' || true; })"
if [[ "$api_secret_rules" == ":get,list,create,update,patch telemetry-token:delete model-provider-anthropic:delete" ]]; then
  ok "the API may delete the Secrets telemetry-token and model-provider-anthropic by name, and no other Secret"
else
  bad "the API's Secret rules are '$api_secret_rules'"
fi
# Substrate's test actors (sandbox-v1 runs any command it is sent) are off
# unless substrate.testActors is true, at install and after adoption alike;
# without the stores and a registry the template runs no Substrate, and the
# chart hands on nothing for them.
for f in test-actors test-actors-adopted; do
  has "$f.env" "$f: substrate.testActors leaves only the components named" 'INFRARED_DISABLED_COMPONENTS="[\"infisical\"]"'
done
has test-actors-named.env "substrate-test-actors named by hand is handed on once" 'INFRARED_DISABLED_COMPONENTS="[\"substrate-test-actors\"]"'
check ghcr-adopted.env "no stores and no registry: nothing left out for the test actors" '^INFRARED_DISABLED_COMPONENTS=' 0
check stores-adopted.yaml "after adoption with the stores, still no Secret" '^kind: Secret$' 0
check backup-key.yaml "the backup bucket's key alone renders infrared-platform-tokens" '^  name: infrared-platform-tokens$' 1
check backup-key.yaml "...with no Cloudflare key" 'cloudflare-api-token' 0
check backup-key.yaml "...and both of the bucket's keys" '^  backup-(access-key-id|secret-access-key): ' 2
# The install's own registry: none by default, so the default render is what it
# was; handed to the operator and the API from the install's values, and still
# once the template's Application carries it.
check defaults.env "no install registry by default" '^INFRARED_REGISTRY=' 0
for f in install stores-adopted; do
  has "$f.env" "$f: the install's registry, to the operator and the API" 'INFRARED_REGISTRY="10.43.0.50:5000"' 2
done

# Gitea: off by default, so every other render leaves it out.
# obj <render> <kind> <name>: that object's document; objn: how many of its lines match.
obj() {
  awk -v k="$2" -v n="$3" '
    function flush() { if (kind == k && name == n) printf "%s", doc; doc = ""; kind = ""; name = "" }
    /^---/ { flush(); next }
    { doc = doc $0 "\n" }
    /^kind: / { kind = $2 }
    /^  name: / && name == "" { name = $2 }
    END { flush() }' "$out/$1.yaml"
}
objn() { obj "$1" "$2" "$3" | grep -cE -- "$4" || true; }
for f in defaults digests adopted other ecr extensions ghcr install ghcr-adopted stores-adopted backup-key; do
  check "$f.yaml" "$f: no Gitea" '^  name: (gitea|gitea-http|gitea-ssh|gitea-shared-storage|infrared-gitea-admin|infrared-gitea-sign-in)$' 0
done
check defaults.env "no Gitea address or admin Secret handed on by default" '^INFRARED_GITEA_' 0
# A fresh install with Gitea: one pod of Gitea 28.5.0 on one volume, its admin
# Secret generated once and kept, its address and that Secret handed on.
gitea_url=http://gitea-http.infrared.svc.cluster.local:3000
has gitea.env "the operator and the API reach Gitea at its Service" "INFRARED_GITEA_URL=\"$gitea_url\"" 2
has gitea.env "the API reads Gitea's admin from infrared-gitea-admin" 'INFRARED_GITEA_ADMIN_SECRET="infrared-gitea-admin"'
check gitea.yaml "five Deployments: Infrared's four and Gitea" '^kind: Deployment$' 5
check gitea.yaml "Gitea 28.5.0, rootless, by digest, in each of its five containers, Infrared's sign-in step among them" \
  'image: "?docker\.gitea\.com/gitea:28\.5\.0-rootless@sha256:[0-9a-f]{64}"?$' 5
if [[ "$(objn gitea Deployment gitea '^  replicas: 1$|^    type: Recreate$')" == 2 ]]; then
  ok "one Gitea pod, replaced with Recreate: its volume is ReadWriteOnce"
else bad "Gitea is not one pod with strategy Recreate"; fi
# The operator's cache grows with the orgs: 480 MiB on the home in October 2026 (workspace TODO 463).
if [[ "$(objn defaults Deployment infrared-operator '^              memory: 512Mi$|^              memory: 1Gi$')" == 2 ]]; then
  ok "the operator requests 512Mi of memory and is limited to 1Gi"
else bad "the operator's memory is not a 512Mi request and a 1Gi limit"; fi
# The API was OOMKilled three times in a week at the old 512Mi (workspace TODO 821): it requests
# what it uses, may double its peak, and reads the limit, so Go collects garbage before the kernel kills it.
if [[ "$(objn defaults Deployment infrared-api '^              memory: 256Mi$|^              memory: 1Gi$')" == 2 ]]; then
  ok "the API requests 256Mi of memory and is limited to 1Gi"
else bad "the API's memory is not a 256Mi request and a 1Gi limit"; fi
# The divisor is spelled out: given none, the API server stores "0", and Argo CD, applying
# server-side, reads it as drift, so the Application never reads Synced and the upgrade guard
# waits until its timeout (0.2.0-rc.3).
if [[ "$(obj defaults Deployment infrared-api | grep -A5 -E '^            - name: MEMORY_LIMIT$' |
  grep -cE '^                resourceFieldRef:$|^                  containerName: api$|^                  resource: limits\.memory$|^                  divisor: "1"$')" == 4 ]]; then
  ok "the API reads its container's memory limit (MEMORY_LIMIT, from the downward API, divisor 1)"
else bad "the API gets no MEMORY_LIMIT from its container's limits.memory with divisor \"1\""; fi
# The operator's the same, on its own container (workspace TODO 1332).
if [[ "$(obj defaults Deployment infrared-operator | grep -A5 -E '^            - name: MEMORY_LIMIT$' |
  grep -cE '^                resourceFieldRef:$|^                  containerName: operator$|^                  resource: limits\.memory$|^                  divisor: "1"$')" == 4 ]]; then
  ok "the operator reads its container's memory limit (MEMORY_LIMIT, from the downward API, divisor 1)"
else bad "the operator gets no MEMORY_LIMIT from its container's limits.memory with divisor \"1\""; fi
# api.strategy Recreate renders no rollingUpdate block: the API server refuses one beside it.
if [[ "$(objn defaults Deployment infrared-api '^    type: RollingUpdate$|^      maxSurge: 1$|^      maxUnavailable: 0$')" == 3 ]]; then
  ok "the API rolls out by default with one pod surged and none unavailable"
else bad "the API default strategy is not RollingUpdate maxSurge 1 maxUnavailable 0"; fi
if [[ "$(objn api-recreate Deployment infrared-api '^    type: Recreate$|^    rollingUpdate:$|^      maxSurge:')" == 1 ]]; then
  ok "api.strategy.type Recreate renders Recreate alone, no rollingUpdate block"
else bad "api.strategy.type Recreate renders a rollingUpdate block beside Recreate (or no Recreate)"; fi
# api.flags (ADR 0058): the ConfigMap infrared-flags, rendered always, under that
# name whatever the release is called, in the release namespace; the API reads it
# by name every 15 seconds. Empty by default: every flag at its default.
if [[ "$(objn defaults ConfigMap infrared-flags '^  namespace: infrared$|^data: \{\}$')" == 2 &&
      "$(objn other ConfigMap infrared-flags '^  namespace: ir-test$|^data: \{\}$')" == 2 ]]; then
  ok "infrared-flags rendered empty by default, under its fixed name in the release namespace"
else bad "infrared-flags is not rendered with data: {} by default under its fixed name in the release namespace"; fi
# Every value a quoted string, the form the API parses: the API server refuses a
# bare bool or int in a ConfigMap, and a values file's int arrives as a float64,
# which toString prints as 1e+06.
if [[ "$(objn flags ConfigMap infrared-flags '^  [a-zA-Z]+: "')" == 3 ]]; then
  ok "api.flags: a string, a bool and an int, each written into infrared-flags as a quoted string"
else bad "infrared-flags does not hold ci/flags-values.yaml's three flags as quoted strings"; fi
if [[ "$(objn flags ConfigMap infrared-flags '^  ciCount: "1000000"$|^  ciSwitch: "true"$')" == 2 ]]; then
  ok "a seven-digit int from a values file renders as its digits, \"1000000\", and a bool as \"true\""
else bad "infrared-flags' int is not \"1000000\" or its bool not \"true\": $(obj flags ConfigMap infrared-flags | grep -E '^  ci' | tr '\n' ' ')"; fi
if [[ -n "$(obj flags-set ConfigMap infrared-flags)" && "$(obj flags-set ConfigMap infrared-flags)" == "$(obj flags ConfigMap infrared-flags)" ]]; then
  ok "the same int from --set, an int64, renders the same infrared-flags"
else bad "the int from --set renders infrared-flags otherwise than from a values file"; fi
# Billing (ADR 0118): nothing by default; on, the keys' Secret is mounted,
# required, and the API is told the prices' lookup keys, never an amount.
check defaults.yaml "no billing by default: no INFRARED_BILLING_* and no billing-stripe volume" 'INFRARED_BILLING_|billing-stripe' 0
check billing.yaml "billing.stripe: the key file, the webhook secret file and the seat price's lookup key reach the API" \
  'INFRARED_BILLING_STRIPE_KEY_FILE|INFRARED_BILLING_STRIPE_WEBHOOK_SECRET_FILE|INFRARED_BILLING_PRICE_SEAT' 3
check billing.yaml "billing.stripe.exemptOrgs reach the API comma-joined" 'value: "darkshift,save-the-world-org"' 1
check billing.yaml "the Secret infrared-billing-stripe is mounted" 'secretName: infrared-billing-stripe' 1
if helm template infrared "$chart" -n infrared -f "$chart/ci/billing-values.yaml" --set billing.stripe.prices.seat= >"$out/billing-noseat.log" 2>&1; then
  bad "billing.stripe.enabled with no seat price renders"
else ok "billing.stripe.enabled with no seat price fails the render"; fi
if helm template infrared "$chart" -n infrared -f "$chart/ci/billing-values.yaml" --set billing.stripe.enrollFrom= >"$out/billing-nofrom.log" 2>&1; then
  bad "billing.stripe.enabled with no enrollFrom renders"
else ok "billing.stripe.enabled with no enrollFrom fails the render: orgs an install already has are never put on the plan by accident"; fi
check billing.yaml "billing.stripe.enrollFrom reaches the API" 'value: "2027-01-15T00:00:00Z"' 1
# Stripe Tax (the owner, 2026-12-21): asked for by default, and not where the account has none set up.
check billing.yaml "billing.stripe.automaticTax: Stripe Tax is asked for by default" 'name: INFRARED_BILLING_AUTOMATIC_TAX' 1
if helm template infrared "$chart" -n infrared -f "$chart/ci/billing-values.yaml" | grep -A1 'name: INFRARED_BILLING_AUTOMATIC_TAX' | grep -q 'value: "true"'; then
  ok "billing.stripe.automaticTax defaults to true"
else bad "billing.stripe.automaticTax does not default to true"; fi
if helm template infrared "$chart" -n infrared -f "$chart/ci/billing-values.yaml" --set billing.stripe.automaticTax=false | grep -A1 'name: INFRARED_BILLING_AUTOMATIC_TAX' | grep -q 'value: "false"'; then
  ok "billing.stripe.automaticTax false reaches the API"
else bad "billing.stripe.automaticTax false does not reach the API"; fi
# The licence shop (ADR 0119): the licence's two lookup keys reach the API with
# billing, and the signing key's Secret is mounted, by its key signing-key
# alone, only when named.
check defaults.yaml "the License CRD is included (synced from infrared-operator api/v0.193.0)" '^    kind: License$' 1
check defaults.yaml "no licence signing key by default" 'INFRARED_LICENSE_SIGNING_KEY_FILE|license-signing' 0
check billing.yaml "the licence's platform and seat prices' lookup keys reach the API" \
  'value: "license\.business\.(platform|seat)_yearly_usd"' 2
check billing.yaml "licenseShop.signingKey: the key file reaches the API" 'value: "/var/run/infrared/license-signing/signing-key"' 1
check billing.yaml "the Secret named by licenseShop.signingKey.existingSecret is mounted read-only, key signing-key" \
  'secretName: infrared-license-signing|key: signing-key|mountPath: /var/run/infrared/license-signing' 3
# Mounted nowhere and no checksum on the API's Deployment: setting a flag leaves
# that Deployment as it was, so a changed flag rolls nothing.
check flags.yaml "infrared-flags is named by its ConfigMap alone: no pod mounts it" 'infrared-flags' 1
if [[ -n "$(obj flags Deployment infrared-api)" && "$(obj flags Deployment infrared-api)" == "$(obj defaults Deployment infrared-api)" ]]; then
  ok "setting api.flags leaves the API's Deployment as it was: no checksum, so a changed flag rolls nothing"
else bad "api.flags changes the API's Deployment, so a changed flag would roll the API"; fi
if obj defaults ClusterRole infrared-api | grep -A1 -xF '    resources: ["configmaps"]' | grep -q '"get"'; then
  ok "the API's ClusterRole gets ConfigMaps: it reads infrared-flags by name"
else bad "the API's ClusterRole does not get ConfigMaps, so it cannot read infrared-flags"; fi
# An environment's detail with the API's rollout flag zoneDiagnostics (workspace
# TODO 750): its namespace's ResourceQuotas, read and never written.
if [[ "$(obj defaults ClusterRole infrared-api | grep -A1 -E '^    resources: \[.*"resourcequotas".*\]$' | grep -c -xF '    verbs: ["get", "list"]')" == 1 ]] \
    && ! obj defaults ClusterRole infrared-api | grep -A1 -E '"resourcequotas"' | grep -qE '"(create|update|patch|delete|watch)"'; then
  ok "the API's ClusterRole gets and lists ResourceQuotas, and writes none: an environment's quotas"
else bad "the API's ClusterRole does not get and list ResourceQuotas alone, so an environment's detail leaves its quotas out"; fi
if [[ "$(objn gitea Deployment gitea '^ +name: infrared-gitea-admin$')" == 2 ]]; then
  ok "Gitea's admin username and password come from infrared-gitea-admin"
else bad "Gitea does not read its admin from infrared-gitea-admin"; fi
if [[ "$(secret gitea infrared-gitea-admin username) $(secret gitea infrared-gitea-admin email)" == "gitea_admin gitea_admin@gitea.local" &&
      "$(secret gitea infrared-gitea-admin password)" =~ ^[A-Za-z0-9]{32}$ &&
      "$(objn gitea Secret infrared-gitea-admin '^    helm\.sh/resource-policy: keep$')" == 1 ]]; then
  ok "infrared-gitea-admin: the admin's username and email, 32 random characters, kept"
else bad "infrared-gitea-admin is not the admin's username, email and a generated password, kept"; fi
svc="$(obj gitea Service gitea-http)"
if grep -qx '  type: ClusterIP' <<<"$svc" && grep -qx '    port: 3000' <<<"$svc" && ! grep -q 'clusterIP: None' <<<"$svc"; then
  ok "Service gitea-http: ClusterIP, not headless, port 3000"
else bad "Service gitea-http is not a ClusterIP Service on port 3000"; fi
pvc="$(obj gitea PersistentVolumeClaim gitea-shared-storage)"
if grep -qx '  storageClassName: "linode-block-storage-retain"' <<<"$pvc" && grep -qx '      storage: 10Gi' <<<"$pvc" &&
   grep -qx '    - ReadWriteOnce' <<<"$pvc" && grep -qx '    helm.sh/resource-policy: keep' <<<"$pvc" &&
   grep -qx '    argocd.argoproj.io/sync-options: Prune=false,Delete=false' <<<"$pvc"; then
  ok "Gitea's claim: 10Gi of the class from values, ReadWriteOnce, kept by helm and never pruned or deleted by Argo CD"
else bad "Gitea's claim is not 10Gi of linode-block-storage-retain, kept and never pruned"; fi
cfg="$(obj gitea Secret gitea-inline-config)"
missing=""
for want in DB_TYPE=sqlite3 SQLITE_JOURNAL_MODE=WAL ADAPTER=memory TYPE=level DISABLE_REGISTRATION=true REQUIRE_SIGNIN_VIEW=true \
    ENABLE_BASIC_AUTHENTICATION=true DISABLE_SSH=true START_SSH_SERVER=false OFFLINE_MODE=true "ROOT_URL=$gitea_url/"; do
  # A section with one key renders on its own line: `database: DB_TYPE=sqlite3`.
  grep -qxE " +([^ :]+: )?$want" <<<"$cfg" || missing="$missing $want"
done
if [[ -z "$missing" ]] && ! grep -q DISABLE_REGULAR_ORG_CREATION <<<"$cfg"; then
  ok "Gitea: SQLite with a write-ahead log, memory cache, LevelDB queue, sign-in, no registration, basic auth, no SSH, ROOT_URL is INFRARED_GITEA_URL/"
else bad "Gitea's settings lack:$missing (or refuse users new organizations, which the API's bot needs)"; fi
# Actions and the package registry off, each a section of one key: no runner
# is registered, and a workflow with none leaves its commit's status pending.
if grep -qxE ' +actions: ENABLED=false' <<<"$cfg" && grep -qxE ' +packages: ENABLED=false' <<<"$cfg"; then
  ok "Gitea: Actions and the package registry off"
else bad "Gitea's Actions or its package registry is not off"; fi
check gitea.yaml "Gitea has no Ingress" '^kind: Ingress$' 0
check gitea.yaml "no database, cache or test pod of the gitea chart's own" '^# Source: infrared-core/charts/gitea/charts/|helm\.sh/hook' 0
# What Argo CD renders once it adopts the release: no admin Secret, which Gitea
# still reads; the address and the Secret's name still handed on; and every
# object of Gitea's as the install rendered it, so adoption changes nothing.
check gitea-adopted.yaml "after adoption infrared-gitea-admin is not rendered" '^  name: infrared-gitea-admin$' 0
check gitea-adopted.yaml "...and Gitea still reads it" '^ +name: infrared-gitea-admin$' 2
has gitea-adopted.env "after adoption the operator and the API still reach Gitea" "INFRARED_GITEA_URL=\"$gitea_url\"" 2
has gitea-adopted.env "after adoption the API still reads Gitea's admin Secret" 'INFRARED_GITEA_ADMIN_SECRET="infrared-gitea-admin"'
check gitea-adopted.yaml "after adoption the only Secrets are Gitea's scripts and settings" '^kind: Secret$' 3
gitea_objs() { awk '/^---/ {p = 0} /^# Source: [^\/]*\/charts\/gitea\// {p = 1} p' "$out/$1.yaml"; }
if [[ -n "$(gitea_objs gitea)" ]] && diff <(gitea_objs gitea) <(gitea_objs gitea-adopted) >"$out/gitea-adoption.diff"; then
  ok "after adoption every object of Gitea's renders as the install's: adoption changes nothing of it"
else cat "$out/gitea-adoption.diff"; bad "Argo CD's render of Gitea differs from the install's"; fi
check other.yaml "other release names its UI Service <release>-infrared" '^  name: other-infrared$'
check other.yaml "other release proxies to its own api" 'value: "http://other-infrared-api:8080"'

# Infrared's code index: off by default, so no render above names it; on, its
# pin joins the images handed to the operator, at install and after adoption,
# and the chart renders nothing more of its own: the gitops template runs it.
for f in defaults digests ecr ghcr install ghcr-adopted stores-adopted; do
  check "$f.env" "$f: no code index handed on" 'code-index' 0
done
ci_pins='{\"api\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000022\",\"tag\":\"one-install-0000002\"},\"code-index\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000026\",\"tag\":\"one-install-0000006\"},\"mcp\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000024\",\"tag\":\"one-install-0000004\"},\"operator\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000021\",\"tag\":\"one-install-0000001\"},\"runner\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000025\",\"tag\":\"one-install-0000005\"},\"ui\":{\"digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000023\",\"tag\":\"one-install-0000003\"}}'
for f in code-index code-index-adopted; do
  has "$f.env" "$f: the code index's pin handed to the operator among the images, as code-index" "INFRARED_IMAGES=\"$ci_pins\""
  has "$f.env" "$f: with the registry it is named by" 'INFRARED_IMAGE_REGISTRY="ghcr.io/darkshiftio"'
done
check code-index.yaml "the code index adds no object of the chart's own: four Deployments" '^kind: Deployment$' 4
# The chart's own pin, by default: enabled alone runs the image it names.
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" --set codeIndex.enabled=true >"$out/code-index-default.yaml"
envs code-index-default
if grep -qF '\"code-index\":{\"default\":true,\"digest\":\"sha256:'"$(awk '/^codeIndex:/ {f = 1} f && /^    digest:/ {print $2; exit}' "$chart/values.yaml" | sed 's/^sha256://')"'\",\"tag\":\"'"$(awk '/^codeIndex:/ {f = 1} f && /^    tag:/ {print $2; exit}' "$chart/values.yaml")"'\"}' "$out/code-index-default.env" &&
   grep -qE '^    tag: v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' <(sed -n '/^codeIndex:/,/^[a-z]/p' "$chart/values.yaml") &&
   grep -qE '^    digest: sha256:[0-9a-f]{64}$' <(sed -n '/^codeIndex:/,/^[a-z]/p' "$chart/values.yaml"); then
  ok "codeIndex.enabled alone hands on the chart's own pin, a release-tagged build by digest, marked default"
else bad "codeIndex.enabled alone does not hand on the chart's pin by digest"; fi
# Only pins that differ from the chart's own defaults are handed on (drift row
# 53): the defaults file is values.yaml's, and an install on the default images
# hands no pin of operator, api, ui, mcp, runner or agent, so a chart upgrade
# moves them.
if "$root/hack/sync-image-defaults.sh" --check; then ok "files/image-defaults.yaml matches values.yaml's pins"
else bad "files/image-defaults.yaml is out of date: run hack/sync-image-defaults.sh"; fi
helm template infrared "$chart" -n infrared --set codeIndex.enabled=true >"$out/code-index-own.yaml"
envs code-index-own
for c in operator api ui mcp runner agent; do
  if [ "$(grep -cF "\\\"$c\\\":" "$out/code-index-own.env" || true)" = 0 ]; then ok "an install on the chart's own images hands no $c pin"
  else bad "an install on the chart's own images hands a $c pin"; fi
done
if grep -qF '\"code-index\":{\"default\":true,' "$out/code-index-own.env"; then ok "its code index pin is handed, marked default"
else bad "its code index pin is not handed marked default"; fi
helm template infrared "$chart" -n infrared --set cloud=aws >"$out/aws-defaults.yaml"
envs aws-defaults
check aws-defaults.env "on ECR with the chart's own images, the registry is handed on" '^INFRARED_IMAGE_REGISTRY="977456087177' 1
check aws-defaults.env "on ECR with the chart's own images, no pin is handed on" '^INFRARED_IMAGES=""$' 1
# objects <render>: each object's kind and name, sorted.
objects() { awk '/^---/ {k = ""} /^kind: / {k = $2} /^  name: / && k {print k "/" $2; k = ""}' "$out/$1.yaml" | sort; }
if diff <(objects stores-adopted) <(objects code-index-adopted) >"$out/code-index.diff"; then
  ok "after adoption the code index renders the same objects as without it"
else cat "$out/code-index.diff"; bad "the code index adds or drops objects of the chart's own"; fi
# Its record and its GitHub App go into infrared-platform-tokens at the install:
# five keys, which the gitops template copies to code-index (code-index-settings
# and code-index-credentials). Without an App its three keys are empty, which
# the code index reads as no credential, so the template's copies always find
# their keys; the record alone renders the Secret; an empty ref is main.
# keys <render>: the data keys of infrared-platform-tokens in that render.
keys() { obj "$1" Secret infrared-platform-tokens | awk '/^data:/ {f = 1; next} f && /^  [a-z]/ {sub(/:.*/, ""); sub(/^  /, ""); print}' | tr '\n' ' ' | sed 's/ $//'; }
ci_keys="code-index-knowledge-url code-index-knowledge-ref code-index-github-app-id code-index-github-app-installation-id code-index-github-app-private-key"
if [[ "$(keys code-index-install)" == "cloudflare-api-token backup-access-key-id backup-secret-access-key $ci_keys" &&
      "$(secret code-index-install infrared-platform-tokens code-index-knowledge-url)" == https://github.com/example-org/knowledge.git &&
      "$(secret code-index-install infrared-platform-tokens code-index-knowledge-ref)" == release-1 &&
      "$(secret code-index-install infrared-platform-tokens code-index-github-app-id)" == 5116570 &&
      "$(secret code-index-install infrared-platform-tokens code-index-github-app-installation-id)" == 166002914 &&
      "$(secret code-index-install infrared-platform-tokens code-index-github-app-private-key)" == ci-app-key &&
      "$(secret code-index-install infrared-platform-tokens cloudflare-api-token)" == ci-cloudflare-token ]]; then
  ok "install: the code index's record and GitHub App in infrared-platform-tokens beside the tokens, trimmed"
else bad "install: infrared-platform-tokens does not hold the code index's record and App as given"; fi
if [[ "$(keys code-index)" == "$ci_keys" &&
      "$(secret code-index infrared-platform-tokens code-index-knowledge-ref)" == release-1 &&
      -z "$(for k in id installation-id private-key; do secret code-index infrared-platform-tokens "code-index-github-app-$k"; done)" ]]; then
  ok "the record alone renders infrared-platform-tokens, the App's three keys empty: public repositories only"
else bad "the code index's record alone does not render its five keys, the App's empty"; fi
if [[ "$(secret code-index-main infrared-platform-tokens code-index-knowledge-ref)" == main ]]; then
  ok "a record with no ref reads main"
else bad "an empty codeIndex.knowledge.ref is not written as main"; fi
check install.yaml "without the code index, none of its keys" '^  code-index-' 0
check code-index-install.yaml "every Secret from values is kept, the tokens' with the code index's keys, and the media volume" '^    helm\.sh/resource-policy: keep$' 8
# Argo CD's render never makes the Secret again: the template's Application
# carries platformTokens.existingSecret with the code index, so even a record
# in an org's values file renders none; and a template from before that, which
# carries codeIndex alone, needs no record and renders none either.
check code-index-adopted.yaml "after adoption with the code index, no Secret: its record and App stay in the install's" '^kind: Secret$' 0
check code-index-adopted-record.yaml "platformTokens.existingSecret: no infrared-platform-tokens from Argo CD, even with the record in values" '^kind: Secret$' 0
check code-index-adopted-old.yaml "a template that carries codeIndex alone renders no Secret and needs no record" '^kind: Secret$' 0
# Agent steps get Infrared's MCP server, with the code tools, at its in-cluster
# listener, only while the code index runs; without it the API's code endpoints
# answer 501 (INFRARED_CODE_INDEX_URL=off).
for f in code-index code-index-adopted; do
  has "$f.env" "$f: steps reach the MCP server's in-cluster listener, by its full name (an actor's DNS takes no search suffix)" \
    'INFRARED_MCP_URL="http://infrared-mcp.infrared.svc.cluster.local:8081/mcp"'
  has "$f.env" "$f: the runner's proxy holds the MCP access Secret's token" 'INFRARED_MCP_ACCESS_SECRET="infrared-mcp-access"'
  # What the operator hands an agent step to dial inside the cluster is a full
  # name: an Agent Substrate actor's DNS forwards only the exact names its egress
  # policy holds, never one with a search suffix (ADR 0089). Only the platform's
  # own pods use INFRARED_API_URL, INFRARED_UI_URL and INFRARED_METRICS_URL, which
  # stay short (the zone gateway reads <service>.<namespace>.svc from the first).
  short="$(grep -E '^INFRARED_[A-Z_]+="https?://[a-z0-9-]+\.[a-z0-9-]+\.svc[:/"]' "$out/$f.env" |
    grep -vE '^INFRARED_(API|UI|METRICS)_URL=' || true)"
  if [[ -z "$short" ]]; then ok "$f: no other short <service>.<namespace>.svc URL handed on, for steps to dial"
  else bad "$f: a short <service>.<namespace>.svc URL a step may dial: $short"; fi
  check "$f.env" "$f: the API reaches the code index at its default address" '^INFRARED_CODE_INDEX_URL=' 0
  if [[ "$(objn "$f" Service infrared-mcp '^    - name: (http|code)$')" == 2 && "$(objn "$f" Service infrared-mcp '^      port: 8081$')" == 1 ]] &&
     [[ "$(objn "$f" Deployment infrared-mcp '^              containerPort: 8081$')" == 1 ]]; then
    ok "$f: infrared-mcp listens for steps on 8081 (code), its Service with it"
  else bad "$f: infrared-mcp has no in-cluster listener on 8081"; fi
done
for f in defaults ghcr install ghcr-adopted stores-adopted; do
  has "$f.env" "$f: no code index, so the API's code endpoints answer 501" 'INFRARED_CODE_INDEX_URL="off"'
  check "$f.env" "$f: no MCP server for steps without the code index" '^INFRARED_MCP_(URL|ACCESS_SECRET)=' 0
  if [[ "$(objn "$f" Service infrared-mcp '^    - name: ')" == 1 ]]; then ok "$f: infrared-mcp's Service has its one public port"
  else bad "$f: infrared-mcp's Service has more than its public port"; fi
done
# infrared-mcp gets its two tokens both ways (workspace TODO 156). As files
# from the Secrets' volumes, mounted read-only and never through a subPath,
# which the kubelet does not update: infrared-mcp 640546c and later reads each
# again at every use, in place of its variable, so a rotation, or a restore
# writing the saved tokens back, needs no restart. And as the two secretKeyRef
# variables, exactly as before, so that an image from before the files still
# asks for a token and never serves /mcp open. The Secrets are the chart's,
# under the release's names, or the existingSecret each names in their place,
# which the chart then does not render. None is optional: without its Secret or
# its key the pod does not start.
mcp_token_files() { # mcp_token_files <render> <Deployment> <token Secret> <access Secret>
  local d
  d="$(obj "$1" Deployment "$2")"
  [[ "$(grep -A4 -xF '            - name: INFRARED_API_TOKEN' <<<"$d")" == "            - name: INFRARED_API_TOKEN
              valueFrom:
                secretKeyRef:
                  name: $3
                  key: token" ]] &&
    [[ "$(grep -A4 -xF '            - name: INFRARED_MCP_TOKEN' <<<"$d")" == "            - name: INFRARED_MCP_TOKEN
              valueFrom:
                secretKeyRef:
                  name: $4
                  key: token" ]] &&
    [[ "$(grep -A1 -xF '            - name: INFRARED_API_TOKEN_FILE' <<<"$d")" == '            - name: INFRARED_API_TOKEN_FILE
              value: "/var/run/infrared/api-token/token"' ]] &&
    [[ "$(grep -A1 -xF '            - name: INFRARED_MCP_TOKEN_FILE' <<<"$d")" == '            - name: INFRARED_MCP_TOKEN_FILE
              value: "/var/run/infrared/mcp-access/token"' ]] &&
    [[ "$d" == *"        - name: api-token
          secret:
            items:
            - key: token
              path: token
            secretName: $3
        - name: mcp-access
          secret:
            items:
            - key: token
              path: token
            secretName: $4
      containers:"* ]] &&
    [[ "$d" == *"            - mountPath: /var/run/infrared/api-token
              name: api-token
              readOnly: true
            - mountPath: /var/run/infrared/mcp-access
              name: mcp-access
              readOnly: true
          args:"* ]] &&
    ! grep -qE 'subPath|optional:' <<<"$d"
}
for c in "defaults infrared-mcp infrared-mcp-token infrared-mcp-access" \
    "adopted infrared-mcp infrared-mcp-token infrared-mcp-access" \
    "mcp-existing infrared-mcp ci-mcp-token ci-mcp-access" \
    "other other-infrared-mcp other-infrared-mcp-token other-infrared-mcp-access"; do
  read -r f d token access <<<"$c"
  if mcp_token_files "$f" "$d" "$token" "$access"; then
    ok "$f: $d gets its tokens from $token and $access as the two variables and as files, mounted read-only"
  else bad "$f: $d does not get its tokens from $token and $access as the two variables and as files, mounted read-only without a subPath"; fi
done
check mcp-existing.yaml "mcp-existing: the chart renders neither MCP Secret nor infrared-api-tokens" \
  '^  name: (infrared-mcp-token|infrared-mcp-access|infrared-api-tokens|ci-mcp-token|ci-mcp-access)$' 0
# C33: the shared-token /mcp stays off infrared-mcp's public listener, which the
# UI's /mcp route and so the install's public name reach, unless
# mcp.sharedEndpoint.public: by default the chart renders no
# INFRARED_MCP_PUBLIC_SHARED and infrared-mcp keeps it off; true renders it on,
# for infrared-mcp alone. The in-cluster code listener (INFRARED_MCP_CODE_LISTEN)
# is never turned off.
for f in defaults code-index; do
  check "$f.yaml" "$f: the shared-token /mcp off the public listener (no INFRARED_MCP_PUBLIC_SHARED)" 'INFRARED_MCP_PUBLIC_SHARED' 0
  check "$f.yaml" "$f: infrared-mcp's code listener for steps stays on" '^ +- name: INFRARED_MCP_CODE_LISTEN$' 0
done
has mcp-shared-public.env "mcp.sharedEndpoint.public: the shared-token /mcp on the public listener" 'INFRARED_MCP_PUBLIC_SHARED="on"'
if [[ "$(objn mcp-shared-public Deployment infrared-mcp '^            - name: INFRARED_MCP_PUBLIC_SHARED$')" == 1 ]]; then
  ok "mcp.sharedEndpoint.public: INFRARED_MCP_PUBLIC_SHARED on infrared-mcp alone"
else bad "mcp.sharedEndpoint.public: INFRARED_MCP_PUBLIC_SHARED is not on infrared-mcp"; fi
# C34: each agent step's own MCP credential. Off, the default, the chart renders
# no INFRARED_STEP_MCP_CREDENTIALS and every step that gets Infrared's MCP server
# carries the shared access token, as before; true renders it, on the operator
# alone. The operator writes infrared-step-tokens itself: no template renders it,
# and steps' way to infrared-mcp is as it was.
for f in defaults install code-index code-index-adopted; do
  check "$f.env" "$f: steps carry the shared MCP access token (no INFRARED_STEP_MCP_CREDENTIALS)" '^INFRARED_STEP_MCP_CREDENTIALS=' 0
done
has step-mcp-credentials.env "runner.stepMCPCredentials: each step's own MCP credential" 'INFRARED_STEP_MCP_CREDENTIALS="true"'
if [[ "$(objn step-mcp-credentials Deployment infrared-operator '^            - name: INFRARED_STEP_MCP_CREDENTIALS$')" == 1 ]]; then
  ok "runner.stepMCPCredentials: INFRARED_STEP_MCP_CREDENTIALS on the operator alone"
else bad "runner.stepMCPCredentials: INFRARED_STEP_MCP_CREDENTIALS is not on the operator"; fi
check step-mcp-credentials.yaml "runner.stepMCPCredentials: on no other Deployment" '^ +- name: INFRARED_STEP_MCP_CREDENTIALS$' 1
has step-mcp-credentials.env "runner.stepMCPCredentials: steps reach the MCP server's in-cluster listener as before" \
  'INFRARED_MCP_URL="http://infrared-mcp.infrared.svc.cluster.local:8081/mcp"'
for f in defaults code-index step-mcp-credentials; do
  check "$f.yaml" "$f: the chart renders no infrared-step-tokens, which the operator alone writes" '^  name: infrared-step-tokens$' 0
done
# infrared-mcp takes each step's own token on its code listener and reads with
# it alone (INFRARED_MCP_STEP_TOKENS=on, workspace TODO 493), with the code index
# or without it: then the code listener is served and steps are told of it all
# the same. Off, the default, infrared-mcp takes the shared token alone.
for f in defaults install code-index code-index-adopted mcp-tools-listed; do
  check "$f.env" "$f: infrared-mcp takes the shared token alone (no INFRARED_MCP_STEP_TOKENS)" '^INFRARED_MCP_STEP_TOKENS=' 0
done
check defaults.env "defaults: no step is told of infrared-mcp without the code index or step credentials" '^INFRARED_MCP_URL=' 0
for f in step-mcp-credentials step-mcp-alone; do
  has "$f.env" "$f: infrared-mcp reads with each step's own token" 'INFRARED_MCP_STEP_TOKENS="on"'
  if [[ "$(objn "$f" Deployment infrared-mcp '^            - name: INFRARED_MCP_STEP_TOKENS$')" == 1 ]]; then
    ok "$f: INFRARED_MCP_STEP_TOKENS on infrared-mcp alone"
  else bad "$f: INFRARED_MCP_STEP_TOKENS is not on infrared-mcp"; fi
  check "$f.yaml" "$f: INFRARED_MCP_STEP_TOKENS on no other Deployment" '^ +- name: INFRARED_MCP_STEP_TOKENS$' 1
done
has step-mcp-alone.env "step-mcp-alone: steps reach the MCP server's in-cluster listener without the code index" \
  'INFRARED_MCP_URL="http://infrared-mcp.infrared.svc.cluster.local:8081/mcp"'
if [[ "$(objn step-mcp-alone Service infrared-mcp '^      port: 8081$')" == 1 && "$(objn step-mcp-alone Deployment infrared-mcp '^              containerPort: 8081$')" == 1 ]]; then
  ok "step-mcp-alone: infrared-mcp's code listener is served without the code index"
else bad "step-mcp-alone: infrared-mcp's code listener is not served"; fi
if [[ "$(objn defaults Service infrared-mcp '^      port: 8081$')" == 0 ]]; then
  ok "defaults: no code listener port without the code index or step credentials"
else bad "defaults: the code listener port is served"; fi
# C15's second half (F28): a role lists the MCP tools it uses. Off, the default,
# the chart renders no INFRARED_MCP_TOOLS_LISTED_REQUIRED, so no step's spec.json
# carries mcpToolsListedRequired and a role that lists none of a server's tools
# gets every one, as before; true renders it, on the operator alone, and nothing
# else changes: the steps' way to infrared-mcp is as it was.
for f in defaults install code-index code-index-adopted step-mcp-credentials; do
  check "$f.env" "$f: a role that lists no MCP tools gets them all, as before (no INFRARED_MCP_TOOLS_LISTED_REQUIRED)" \
    '^INFRARED_MCP_TOOLS_LISTED_REQUIRED=' 0
done
has mcp-tools-listed.env "runner.mcpToolsListed.required: a role lists the MCP tools it uses" 'INFRARED_MCP_TOOLS_LISTED_REQUIRED="true"'
if [[ "$(objn mcp-tools-listed Deployment infrared-operator '^            - name: INFRARED_MCP_TOOLS_LISTED_REQUIRED$')" == 1 ]]; then
  ok "runner.mcpToolsListed.required: INFRARED_MCP_TOOLS_LISTED_REQUIRED on the operator alone"
else bad "runner.mcpToolsListed.required: INFRARED_MCP_TOOLS_LISTED_REQUIRED is not on the operator"; fi
check mcp-tools-listed.yaml "runner.mcpToolsListed.required: on no other Deployment" '^ +- name: INFRARED_MCP_TOOLS_LISTED_REQUIRED$' 1
has mcp-tools-listed.env "runner.mcpToolsListed.required: steps reach the MCP server's in-cluster listener as before" \
  'INFRARED_MCP_URL="http://infrared-mcp.infrared.svc.cluster.local:8081/mcp"'
check mcp-tools-listed.env "runner.mcpToolsListed.required: steps carry the shared MCP access token as before" '^INFRARED_STEP_MCP_CREDENTIALS=' 0
# The install's own MCP servers for agent steps (runner.mcpServers, workspace
# TODO 1447): none by default, and one is on the operator alone, as JSON, with
# its Secret's name and never a token. The rest of the chart is as it was.
for f in defaults install code-index code-index-adopted step-mcp-credentials mcp-tools-listed; do
  check "$f.env" "$f: no MCP server of the install's own (no INFRARED_RUNNER_MCP_SERVERS)" '^INFRARED_RUNNER_MCP_SERVERS=' 0
done
has mcp-servers.env "runner.mcpServers: the server as the operator reads it" \
  'INFRARED_RUNNER_MCP_SERVERS="{\"observability\":{\"existingSecret\":\"agent-tools-observability\",\"tools\":[\"view_logs\",\"query_logs\"],\"url\":\"https://mcp.example.com/api/mcp\"}}"'
if [[ "$(objn mcp-servers Deployment infrared-operator '^            - name: INFRARED_RUNNER_MCP_SERVERS$')" == 1 ]]; then
  ok "runner.mcpServers: INFRARED_RUNNER_MCP_SERVERS on the operator alone"
else bad "runner.mcpServers: INFRARED_RUNNER_MCP_SERVERS is not on the operator"; fi
check mcp-servers.yaml "runner.mcpServers: on no other Deployment" '^ +- name: INFRARED_RUNNER_MCP_SERVERS$' 1
# Each org's own Gitea user for its agent steps (runner.giteaStepsUser, the Fix
# plan's C20): off, no INFRARED_GITEA_STEPS_USER, and the API alone reads Gitea's
# site admin, as before; true with the chart's Gitea, the switch and the admin
# Secret's name on the operator, and nothing else changed; true without Gitea,
# nothing. The operator writes each org's gitea-steps itself: no template renders it.
for f in defaults install gitea gitea-adopted gitea-steps-user-nogitea; do
  check "$f.env" "$f: steps' Gitea tokens are the bot's (no INFRARED_GITEA_STEPS_USER)" '^INFRARED_GITEA_STEPS_USER=' 0
done
has gitea-steps-user.env "runner.giteaStepsUser: each org's own Gitea user for its agent steps" 'INFRARED_GITEA_STEPS_USER="true"'
if [[ "$(objn gitea-steps-user Deployment infrared-operator '^            - name: INFRARED_GITEA_(STEPS_USER|ADMIN_SECRET)$')" == 2 ]]; then
  ok "runner.giteaStepsUser: INFRARED_GITEA_STEPS_USER and INFRARED_GITEA_ADMIN_SECRET on the operator"
else bad "runner.giteaStepsUser: INFRARED_GITEA_STEPS_USER and INFRARED_GITEA_ADMIN_SECRET are not both on the operator"; fi
check gitea-steps-user.yaml "runner.giteaStepsUser: on no other Deployment" '^ +- name: INFRARED_GITEA_STEPS_USER$' 1
has gitea-steps-user.env "runner.giteaStepsUser: the operator and the API read Gitea's site admin from infrared-gitea-admin" \
  'INFRARED_GITEA_ADMIN_SECRET="infrared-gitea-admin"' 2
if diff "$out/gitea.yaml" "$out/gitea-steps-user.yaml" | grep -E '^[<>]' |
    grep -vxE '> +(# .*|- name: INFRARED_GITEA_(STEPS_USER|ADMIN_SECRET)|value: "(true|infrared-gitea-admin)")' | grep -q .; then
  diff "$out/gitea.yaml" "$out/gitea-steps-user.yaml" || true; bad "runner.giteaStepsUser changes more than the operator's two variables"
else ok "runner.giteaStepsUser: the operator's two variables, and nothing else, added to the Gitea render"; fi
check gitea-steps-user-nogitea.env "runner.giteaStepsUser without Gitea: nothing of Gitea handed on" '^INFRARED_GITEA_' 0
# Each org's own Gitea user for Infrared's approvals (operator.giteaReviewUser): off, no
# INFRARED_GITEA_REVIEW_USER anywhere; true with the chart's Gitea, the switch and the admin
# Secret's name on the operator, and nothing else changed; with the steps user too, the admin
# Secret's name once; true without Gitea, nothing. The operator writes each org's gitea-review
# itself: no template renders it.
for f in defaults install gitea gitea-adopted gitea-steps-user gitea-steps-user-nogitea gitea-review-user-nogitea; do
  check "$f.env" "$f: no approval is posted at the forge (no INFRARED_GITEA_REVIEW_USER)" '^INFRARED_GITEA_REVIEW_USER=' 0
done
has gitea-review-user.env "operator.giteaReviewUser: each org's own Gitea user for Infrared's approvals" 'INFRARED_GITEA_REVIEW_USER="true"'
if [[ "$(objn gitea-review-user Deployment infrared-operator '^            - name: INFRARED_GITEA_(REVIEW_USER|ADMIN_SECRET)$')" == 2 ]]; then
  ok "operator.giteaReviewUser: INFRARED_GITEA_REVIEW_USER and INFRARED_GITEA_ADMIN_SECRET on the operator"
else bad "operator.giteaReviewUser: INFRARED_GITEA_REVIEW_USER and INFRARED_GITEA_ADMIN_SECRET are not both on the operator"; fi
check gitea-review-user.yaml "operator.giteaReviewUser: on no other Deployment" '^ +- name: INFRARED_GITEA_REVIEW_USER$' 1
check gitea-review-user.env "operator.giteaReviewUser alone: no steps user" '^INFRARED_GITEA_STEPS_USER=' 0
has gitea-review-user.env "operator.giteaReviewUser: the operator and the API read Gitea's site admin from infrared-gitea-admin" \
  'INFRARED_GITEA_ADMIN_SECRET="infrared-gitea-admin"' 2
if diff "$out/gitea.yaml" "$out/gitea-review-user.yaml" | grep -E '^[<>]' |
    grep -vxE '> +(# .*|- name: INFRARED_GITEA_(REVIEW_USER|ADMIN_SECRET)|value: "(true|infrared-gitea-admin)")' | grep -q .; then
  diff "$out/gitea.yaml" "$out/gitea-review-user.yaml" || true; bad "operator.giteaReviewUser changes more than the operator's two variables"
else ok "operator.giteaReviewUser: the operator's two variables, and nothing else, added to the Gitea render"; fi
if [[ "$(objn gitea-review-steps-user Deployment infrared-operator '^            - name: INFRARED_GITEA_(REVIEW_USER|STEPS_USER)$')" == 2 ]] &&
   [[ "$(objn gitea-review-steps-user Deployment infrared-operator '^            - name: INFRARED_GITEA_ADMIN_SECRET$')" == 1 ]]; then
  ok "operator.giteaReviewUser with runner.giteaStepsUser: both switches, and INFRARED_GITEA_ADMIN_SECRET once"
else bad "operator.giteaReviewUser with runner.giteaStepsUser: not both switches, or INFRARED_GITEA_ADMIN_SECRET not exactly once"; fi
if diff "$out/gitea-steps-user.yaml" "$out/gitea-review-steps-user.yaml" | grep -E '^[<>]' |
    grep -vxE '> +(# .*|- name: INFRARED_GITEA_REVIEW_USER|value: "true")' | grep -q .; then
  diff "$out/gitea-steps-user.yaml" "$out/gitea-review-steps-user.yaml" || true
  bad "operator.giteaReviewUser changes more than one variable of the steps user's render"
else ok "operator.giteaReviewUser: one variable, and nothing else, added to the steps user's render"; fi
check gitea-review-user-nogitea.env "operator.giteaReviewUser without Gitea: nothing of Gitea handed on" '^INFRARED_GITEA_' 0
for f in gitea gitea-review-user gitea-review-steps-user; do
  check "$f.yaml" "$f: the chart renders no gitea-review, which the operator alone writes" '^  name: gitea-review$' 0
done
for f in gitea gitea-steps-user; do
  check "$f.yaml" "$f: the chart renders no gitea-steps, which the operator alone writes" '^  name: gitea-steps$' 0
done

# lines <object text> <whole lines...>: true when every line is in the object.
lines() { local o="$1" l; shift; for l in "$@"; do grep -qxF -- "$l" <<<"$o" || { echo "  missing: $l"; return 1; }; done; }

# Backups: the operator writes the backup CronJob from the Installation's
# spec.backup, and the chart renders none, and no CronJob at all. The backup
# values only seed spec.backup: none by default, so every render above hands
# nothing on; set, they reach the operator as INFRARED_BACKUP and
# INFRARED_COPIES in spec.backup's own shape, the same after adoption, whose
# `infrared` Application carries the same values.
check defaults.env "no backup settings, Zot retention or restore handed on by default" '^INFRARED_(COPIES|REGISTRY_RETENTION|RESTORE)=' 0
for f in defaults digests adopted ghcr install ghcr-adopted stores-adopted gitea gitea-adopted backups backups-nogitea backups-adopted restore; do
  check "$f.yaml" "$f: no CronJob, and nothing of the old copies" '^kind: CronJob$|infrared-objects-copy|infrared-gitea-dump|objects-copy-s3|gitea-dump-s3|copy-objects' 0
done
for f in defaults digests adopted ghcr install ghcr-adopted stores-adopted gitea gitea-adopted; do
  check "$f.yaml" "$f: no restore" '^  name: (infrared-restore|infrared-gitea-restore)$' 0
done
recipient=age1ql3z7hjy54pw3hyww5ayyfg7zqgvc7w3j2elw8zmrj2kg5sfn9aqmcac8p
backup_json='{\"bucket\":\"ci-backup\",\"endpoint\":\"https://backup.example.com\",\"prefix\":\"ci-mgmt\",\"region\":\"us-east-1\"}'
copies_json='{\"mirror\":{\"schedule\":\"47 * * * *\"},\"postgres\":{\"archive\":true},\"recipients\":[\"'"$recipient"'\"],\"retention\":\"10d\",\"schedule\":\"35 * * * *\"}'
retention_json='{\"gcDelay\":\"30m\",\"gcInterval\":\"2h\",\"keepNewest\":20,\"keepTags\":[\"^v[0-9]\",\"^release-\"],\"untaggedAfter\":\"48h\"}'
for f in backups backups-adopted; do
  has "$f.env" "$f: the backup bucket and its prefix, as JSON, for spec.backup.destination" "INFRARED_BACKUP=\"$backup_json\""
  has "$f.env" "$f: the backups' settings in spec.backup's shape, as JSON" "INFRARED_COPIES=\"$copies_json\""
  has "$f.env" "$f: Zot's retention handed to the operator, as JSON" "INFRARED_REGISTRY_RETENTION=\"$retention_json\""
done
# A setting alone hands on only what is set, under spec.backup's names.
helm template infrared "$chart" -n infrared --set backup.recipients[0]="$recipient" >"$out/recipient-alone.yaml"
helm template infrared "$chart" -n infrared --set backup.postgres.archive=true --set-string 'backup.mirror.schedule=17 * * * *' \
  >"$out/archive-alone.yaml"
envs recipient-alone; envs archive-alone
has recipient-alone.env "a recipient alone: only the recipients" "INFRARED_COPIES=\"{\\\"recipients\\\":[\\\"$recipient\\\"]}\""
has archive-alone.env "the archive and the mirror's schedule alone: only those" 'INFRARED_COPIES="{\"mirror\":{\"schedule\":\"17 * * * *\"},\"postgres\":{\"archive\":true}}"'
check recipient-alone.env "...and no bucket handed on without one" '^INFRARED_BACKUP=' 0
# The backup Job's account, which the operator's CronJob names: rendered
# always, since the destination and the recipients can be set in Infrared
# after the install; read only, as infrared-objects-copy was; the same after
# adoption.
same=1
for f in defaults install backups-adopted other; do
  ns=infrared; [[ "$f" == other ]] && ns=ir-test
  # The binding names the role (roleRef) and the account in the release's namespace.
  [[ "$(objn "$f" ServiceAccount infrared-backup "^  namespace: $ns\$")" == 1 ]] \
    && [[ "$(objn "$f" ClusterRoleBinding infrared-backup '^  name: infrared-backup$')" == 2 ]] \
    && [[ "$(objn "$f" ClusterRoleBinding infrared-backup "^    name: infrared-backup\$|^    namespace: $ns\$")" == 2 ]] || same=0
done
backup_role="$(obj defaults ClusterRole infrared-backup)"
if [[ "$same" == 1 ]] && [[ "$(grep -E '^ +verbs:' <<<"$backup_role" | sort -u)" == '    verbs: ["get", "list"]' ]] \
    && grep -qxF '  - apiGroups: ["infrared.darkshift.io"]' <<<"$backup_role" \
    && grep -qxF '    resources: ["namespaces", "secrets", "configmaps"]' <<<"$backup_role" \
    && [[ "$(obj install ClusterRole infrared-backup)" == "$(obj backups-adopted ClusterRole infrared-backup)" ]]; then
  ok "infrared-backup: the backup Job's account, rendered always, reads Infrared's kinds, namespaces, Secrets and ConfigMaps, and writes nothing"
else bad "the backup Job's account infrared-backup is missing, bound wrong, or not read-only"; fi
# The operator writes the backup CronJob: its rules let it (hack/sync-operator.sh,
# from the operator's role).
op_rules="$(awk '/BEGIN GENERATED RULES/{f=1;next} /END GENERATED RULES/{f=0} f' "$chart/templates/operator/clusterrole.yaml")"
if grep -A12 -xF -- '- apiGroups:' <<<"$op_rules" | awk '/^- apiGroups:/ {g = ""} /^  - batch$/ {g = "batch"} g == "batch" && /^  - cronjobs$/ {c = 1} END {exit !c}' \
    && [[ "$(awk '/^  - cronjobs$/ {f = 1; next} f && /^  verbs:/ {v = 1; next} v && /^  - / {printf "%s ", $2; next} v {exit}' <<<"$op_rules")" == "create delete get list patch update watch " ]]; then
  ok "the operator may create, update and delete CronJobs, for the backup CronJob it writes"
else bad "the operator's generated rules do not cover cronjobs (run hack/sync-operator.sh against an operator that has them)"; fi
# The operator moves the AgentWorkflows an org never edited to the current catalog
# with an update, deletes an untouched copy of one the catalog retired, and
# patches one's spec.enabled for a default turned off or a renamed entry
# (infrared-docs-internal ADR 0084). Without each right the Organization is
# Degraded (SeedFailed) instead of taking the new catalog.
wf_verbs="$(awk '/^  - agentworkflows$/ {f = 1; next} f && /^  verbs:/ {v = 1; next} v && /^  - / {printf " %s ", $2; next} v {exit}' <<<"$op_rules")"
if [[ "$wf_verbs" == *" update "* && "$wf_verbs" == *" delete "* && "$wf_verbs" == *" patch "* ]]; then
  ok "the operator may update, patch and delete AgentWorkflows, for the catalog upgrades, renames and retirements it makes"
else bad "the operator's generated rules do not let it update, patch and delete AgentWorkflows (run hack/sync-operator.sh against an operator that has the right)"; fi
# The Installation keeps spec.backup and status.backup: without them in the CRD
# the API server would drop what the operator seeds and reports.
check defaults.yaml "Installation CRD has spec.backup and status.backup" '^              backup:$' 2

# A restore at install: the operator, the API and the Job infrared-restore get
# INFRARED_RESTORE; the Job's every right is in the ClusterRoleBinding
# infrared-restore; Gitea starts with no pod, and infrared-gitea-restore fills
# its volume as Gitea's user, reading the restore's plan alone. The identity is
# a Secret made before the install: the chart renders none. Argo CD's render,
# which carries no restore, renders none of it (backups-adopted, above). A
# restore names its backup by a time, or by its stamp (restore.point, what `ir
# restore --backup-artifact` passes), never both.
has restore.env "the operator, the API and the restore Job get INFRARED_RESTORE, as JSON" 'INFRARED_RESTORE="{\"from\":\"2026-10-03T05:00:00Z\"}"' 3
has restore-point.env "...and with restore.point, the backup by its stamp" 'INFRARED_RESTORE="{\"point\":\"20261006T010500Z\"}"' 3
has restore.env "the operator and both restore Jobs read the bucket and its prefix" "INFRARED_BACKUP=\"$backup_json\"" 3
# The bucket's key: both restore Jobs read it from infrared-platform-tokens for
# an S3 bucket (Linode's among them); with Google Cloud Storage, no Job and no
# Secret carries a key: the ServiceAccounts infrared-restore and
# infrared-gitea-restore are the identity, granted the bucket's role outside
# Infrared, as the operator's own and infrared-backup's are. The operator still
# gets the bucket as JSON, with Google's endpoint.
check restore.yaml "both restore Jobs read the bucket's key from infrared-platform-tokens" '^ +key: backup-(access-key-id|secret-access-key)$' 4
check restore-gcs.yaml "with Google Cloud Storage no restore Job mounts a key" '^ +- name: AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)$' 0
check restore-gcs.yaml "...and both restore Jobs still run as their ServiceAccounts" '^      serviceAccountName: infrared-(gitea-)?restore$' 2
check restore-gcs.yaml "...infrared-backup's ServiceAccount, ClusterRole and binding are rendered as always" '^  name: infrared-backup$' 4
check backups-gcs.yaml "...and infrared-platform-tokens holds the Cloudflare token alone, no bucket key" '^  backup-(access-key-id|secret-access-key): ' 0
check backups-gcs.yaml "...the Secret itself still rendered for the Cloudflare token" '^  name: infrared-platform-tokens$' 1
has restore-gcs.env "...the operator and both restore Jobs read the Google bucket, its region the location" \
  'INFRARED_BACKUP="{\"bucket\":\"darkshift-preprod-backup\",\"endpoint\":\"https://storage.googleapis.com\",\"prefix\":\"ci-mgmt\",\"region\":\"us-central1\"}"' 3
check backups-gcs.env "...and INFRARED_COPIES carries no archive with Google Cloud Storage" 'INFRARED_COPIES=.*archive' 0
check backups-adopted.yaml "after adoption no restore is rendered" 'INFRARED_RESTORE|^  name: infrared-(gitea-)?restore$' 0
# Each reader takes its whole input: one that stops early fails the pipe (SIGPIPE).
op_image="$(obj restore Deployment infrared-operator | awk '/^ +image: / && !n {print $2; n = 1}')"
rj="$(obj restore Job infrared-restore)"
if lines "$rj" '      serviceAccountName: infrared-restore' "          image: $op_image" '            - restore' \
    '            - --identity-file=/var/run/infrared/backup-identity/identity' '          values: [2, 3]' \
    '            secretName: infrared-backup-identity' '            optional: true' '            defaultMode: 0440' '        fsGroup: 65532' \
    '                  name: infrared-platform-tokens' '                  key: backup-access-key-id'; then
  ok "infrared-restore: the operator's restore mode, the identity from a Secret made before the install, read by its group alone"
else bad "the Job infrared-restore is wrong"; fi
# The restore container tells Go its memory (workspace TODO 823): GOMEMLIMIT at 90 percent of its
# 1Gi limit, set in the template since only the manager reads MEMORY_LIMIT, so the collector
# works before the kernel kills the pod.
restore_box="$(awk '/^        - name: restore$/ {p = 1} p' <<<"$rj")"
if [[ "$(grep -A1 -E '^            - name: GOMEMLIMIT$' <<<"$restore_box" | grep -cxF '              value: "920MiB"')" == 1 ]] \
    && lines "$restore_box" '            limits:' '              memory: 1Gi' \
    && [[ "$(grep -c 'GOMEMLIMIT$' <<<"$rj")" == 1 ]]; then
  ok "infrared-restore's container sets Go's soft limit, GOMEMLIMIT 920MiB, 90 percent of its 1Gi limit"
else bad "infrared-restore's container has no GOMEMLIMIT of 920MiB under its 1Gi limit"; fi
# The Postgres step (agreed with the operator's restore mode): a native sidecar
# from the platform's Postgres image shares the memory-backed emptyDir
# postgres-restore at /restore/postgres with the restore container, as the
# pod's user (libpq ignores a .pgpass another uid could read); the Job's
# failure policy reads the restore container's exit code alone.
pg_image="$(awk '/^  postgresImage: / {gsub(/"/, "", $2); print $2}' "$chart/values.yaml")"
pg_side="$(awk '/^        - name: postgres$/ {p = 1} p && /^      containers:$/ {exit} p' <<<"$rj")"
if lines "$pg_side" "          image: \"$pg_image\"" '          restartPolicy: Always' '              value: postgres-rw.stores.svc' \
      '              value: require' '              value: /restore/postgres/.pgpass' '              mountPath: /restore/postgres' \
    && lines "$rj" '          containerName: restore' '        - name: postgres-restore' '            medium: Memory' '            sizeLimit: 512Mi' \
    && [[ "$(grep -c '^              mountPath: /restore/postgres$' <<<"$rj")" == 2 ]] \
    && ! grep -q 'runAsUser' <<<"$pg_side" \
    && [[ "$pg_image" == *@sha256:* ]] \
    && [[ "$(grep -c '^  postgresImage: ' "$chart/values.yaml")" == 1 ]]; then
  ok "infrared-restore's Postgres sidecar: restore.postgresImage, the shared memory-backed emptyDir at /restore/postgres, the pod's user, the restore container's exit code alone"
else bad "infrared-restore's Postgres sidecar, its volume or the Job's failure policy is wrong"; fi
# The sidecar's script, run against fakes of psql and pg_restore: it restores
# each database listed in ready once, as its role, with the note in the same
# transaction; a retry finds the note and restores nothing; a database with
# tables and no note, a ready without a point, or a name it cannot quote is
# refused with `failed`.
pg_script="$(awk '/^            - \|$/ {s = 1; next} s && /^              / {sub(/^              /, ""); print; next} s && /^$/ {print; next} s {exit}' <<<"$pg_side")"
fakes="$out/pg-fakes" && rm -rf "$fakes" && mkdir -p "$fakes/bin"
cat >"$fakes/bin/psql" <<'FAKE'
#!/usr/bin/env bash
# A fake psql over files in $FAKE: note-<db> (the database's comment) and
# tables-<db> (its count of tables); -f runs a restore, logged in $FAKE/log.
db="" cmd="" file=""
while [ $# -gt 0 ]; do
  case "$1" in --dbname=*) db="${1#--dbname=}" ;; -c) cmd="$2"; shift ;; -f) file="$2"; shift ;; esac
  shift
done
if [ -n "$file" ]; then
  echo "restore $db: $(head -1 "$file")" >>"$FAKE/log"
  sed -n "s/^COMMENT ON DATABASE \"$db\" IS '\(.*\)';\$/\1/p" "$file" >"$FAKE/note-$db"
  echo 1 >"$FAKE/tables-$db"
  exit 0
fi
case "$cmd" in
  "SELECT 1") echo 1 ;;
  *shobj_description*) cat "$FAKE/note-$db" 2>/dev/null || true ;;
  *pg_tables*) cat "$FAKE/tables-$db" 2>/dev/null || echo 0 ;;
esac
FAKE
cat >"$fakes/bin/pg_restore" <<'FAKE'
#!/usr/bin/env bash
# A fake pg_restore: the dump's lines as SQL, after the flags it was given.
out="" args=""
while [ $# -gt 1 ]; do
  case "$1" in -f) out="$2"; shift ;; *) args="$args $1" ;; esac
  shift
done
{ echo "-- pg_restore$args"; cat "$1"; } >"$out"
FAKE
chmod +x "$fakes/bin/psql" "$fakes/bin/pg_restore"
# pg_run <case> <ready file's text>: runs the script until it writes done or
# failed (10 s at most), then stops it; prints which, and the file's text.
pg_run() {
  local dir="$fakes/$1" pid
  mkdir -p "$dir"
  rm -f "$dir/done" "$dir/failed"
  printf 'CREATE TABLE runs (id int);\n' >"$dir/substrate.dump"
  printf '%s\n' "$2" >"$dir/ready"
  RESTORE_DIR="$dir" FAKE="$fakes" PATH="$fakes/bin:$PATH" sh -ec "$pg_script" >"$dir/log" 2>&1 & pid=$!
  for _ in $(seq 1 100); do
    if [ -f "$dir/done" ] || [ -f "$dir/failed" ]; then break; fi
    sleep 0.1
  done
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  if [ -f "$dir/done" ]; then echo "done"; elif [ -f "$dir/failed" ]; then echo "failed: $(cat "$dir/failed")"; else echo none; fi
}
rm -f "$fakes"/note-* "$fakes"/tables-* "$fakes/log"
first="$(pg_run first $'point 20261006T010500Z\nsubstrate substrate')"
again="$(pg_run again $'point 20261006T010500Z\nsubstrate substrate')"
pg_log='restore substrate: -- pg_restore --no-owner --no-privileges --no-comments --role=substrate'
if [[ "$first" == "done" && "$again" == "done" && "$(cat "$fakes/log")" == "$pg_log" ]] \
    && [[ "$(cat "$fakes/note-substrate")" == "infrared-restore 20261006T010500Z: restored" ]] \
    && grep -qF 'restored substrate from its dump, as substrate' "$fakes/first/log" && [ ! -e "$fakes/first/substrate.sql" ] \
    && grep -qF 'was restored for the restore from 20261006T010500Z already' "$fakes/again/log"; then
  ok "the Postgres sidecar restores each database once, as its role, with the note; a retry restores nothing"
else bad "the Postgres sidecar's restore is wrong (first: $first; again: $again; log: $(cat "$fakes/log" 2>/dev/null))"; fi
other="$(pg_run other $'point 20261007T010500Z\nsubstrate substrate')"
nopoint="$(pg_run nopoint 'substrate substrate')"
quoted="$(pg_run quoted $'point 20261006T010500Z\nSubstrate substrate')"
if [[ "$other" == "failed: substrate is not empty (1 tables) and carries no note of the restore from 20261007T010500Z: refusing to restore over it" ]] \
    && [[ "$nopoint" == failed:*"names no point"* ]] && [[ "$quoted" == failed:*"lowercase names" ]] \
    && [[ "$(cat "$fakes/log")" == "$pg_log" ]]; then
  ok "the Postgres sidecar refuses a database with tables and no note of this restore, a ready without a point, and a name it cannot quote"
else bad "the Postgres sidecar's refusals are wrong (other: $other; no point: $nopoint; quoted: $quoted)"; fi
if [[ "$(objn restore ClusterRoleBinding infrared-restore '^  name: infrared-restore$')" == 2 ]] \
    && [[ "$(grep -cE '^kind: (Role|RoleBinding)$' <<<"$(obj restore Role infrared-restore; obj restore RoleBinding infrared-restore)" || true)" == 0 ]] \
    && [[ "$(obj restore ClusterRole infrared-restore | grep -cE '"delete"' || true)" == 0 ]]; then
  ok "infrared-restore's rights are all in the ClusterRoleBinding infrared-restore, and none deletes"
else bad "infrared-restore's rights are not all in its one ClusterRoleBinding, or one deletes"; fi
gr="$(obj restore Job infrared-gitea-restore)"
if lines "$gr" '      serviceAccountName: infrared-gitea-restore' "          image: $op_image" '            - gitea-restore' '            - --data=/data' \
    '            claimName: gitea-shared-storage' '        runAsUser: 1000' '        fsGroup: 1000' '            defaultMode: 0440' \
    && [[ "$(obj restore Role infrared-gitea-restore | grep -E '^ +(resourceNames|verbs):' | tr -s ' ')" == $' resourceNames: ["infrared-restore"]\n verbs: ["get"]' ]] \
    && [[ "$(objn restore Deployment gitea '^  replicas: 0$')" == 1 ]]; then
  ok "infrared-gitea-restore fills Gitea's volume as Gitea's user, reading the restore's plan alone, while Gitea has no pod"
else bad "the Job infrared-gitea-restore, its Role, or Gitea's replicas are wrong"; fi
check restore.yaml "the chart renders no identity Secret" '^  name: infrared-backup-identity$' 0

# Extensions: off by default; with ui.extensions, the UI proxies only the declared paths.
# ext_env <render>: the UI's proxy secret variables, NAME=<Secret>/<key>, in order.
ext_env() {
  yq -o json -I0 'select(.kind == "Deployment" and .metadata.name == "infrared-ui") | .spec.template.spec.containers[0].env[]
    | select(.name | test("^INFRARED_EXT_PROXY_SECRET")) | .name + "=" + .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key' \
    "$out/$1.yaml" | tr -d '"' | tr '\n' ' ' | sed 's/ $//'
}
# ext_server <render> <id>: the proxy secret placeholder of each of that extension's locations, in order.
ext_server() {
  yq 'select(.kind == "ConfigMap" and .metadata.name == "infrared-ui-extensions") | .data["server.conf"]' "$out/$1.yaml" |
    awk -v id="$2" '/^location \^~ \/ext\// {in_ext = index($3, "/ext/" id "/") == 1} in_ext && /X-Infrared-Proxy-Secret/ {gsub(/[";]/, "", $3); print $3}' |
    tr '\n' ' ' | sed 's/ $//'
}
check defaults.yaml "no extensions by default: no ConfigMap of theirs" '^  name: infrared-ui-extensions$' 0
check defaults.yaml "no extensions by default: no mount" 'infrared-ui/extensions' 0
check defaults.yaml "no extensions by default: no proxy secret env" 'INFRARED_EXT_PROXY_SECRET' 0
check defaults.yaml "no extensions by default: no checksum annotation" 'checksum/extensions' 0
check extensions.yaml "extensions ConfigMap <fullname>-ui-extensions" '^  name: infrared-ui-extensions$' 1
check extensions.yaml "extensions ConfigMap keys" '^  (extensions\.json|http\.conf|server\.conf): \|$' 3
check extensions.yaml "extensions.json carries no upstream" '"upstream"' 0
check extensions.yaml "extensions.json defaults the entry" '"entry": "/ext/back-office/ui/entry\.js"' 1
check extensions.yaml "extensions.json defaults the icon" '"icon": "puzzle"' 1
check extensions.yaml "one resolver, filled in by start-nginx" '^    resolver __EXT_RESOLVER__ valid=30s;$' 1
check extensions.yaml "upstream ext_<id> with '-' as '_'" '^    upstream ext_(back_office|field_notes) \{$' 2
check extensions.yaml "upstream resolves its FQDN at run time" '^      server back-office\.back-office\.svc\.cluster\.local:8080 resolve;$' 1
check extensions.yaml "back-office proxies v1 and ui only" '^    location \^~ /ext/back-office/[a-z0-9_-]+/ \{$' 2
check extensions.yaml "v1 prefix stripped to the upstream" '^      proxy_pass http://ext_back_office/v1/;$' 1
check extensions.yaml "declared paths only for field-notes" '^    location \^~ /ext/field-notes/(api|ui)/ \{$' 2
check extensions.yaml "everything else under /ext/<id>/ is 404" '^    location \^~ /ext/(back-office|field-notes)/ \{$' 2
# Each proxied location asks the check first: field-notes' two as ever, back-office's two by its name, since
# its entry lists roles (asserted with the roles, below).
check extensions.yaml "every proxied location asks the check first" '^      auth_request /_ext_auth(/[a-z][a-z0-9-]*)?;$' 4
check extensions.yaml "an extension that lists no roles asks /_ext_auth, as before" '^      auth_request /_ext_auth;$' 2
check extensions-shared.yaml "...and so does every location where no entry lists a role" '^      auth_request /_ext_auth;$' 4
check extensions.yaml "login from the auth response" '^      proxy_set_header X-Infrared-Github [$]ext_github;$' 4
# The check answers with one of two headers (the API's rollout flag slotGoogleIdentity; ADR 0042's A13): each
# location reads both and sends both, and an empty value sends no header and replaces the browser's own, so a
# browser can set neither.
check extensions.yaml "the login is read from the auth response in every location" '^      auth_request_set [$]ext_github [$]upstream_http_x_infrared_github;$' 4
check extensions.yaml "the User is read from the auth response in every location" '^      auth_request_set [$]ext_user [$]upstream_http_x_infrared_user;$' 4
check extensions.yaml "the User from the auth response, beside the login" '^      proxy_set_header X-Infrared-User [$]ext_user;$' 4
check extensions.yaml "nothing but the auth response's variables sets the two names" '^ +(auth_request_set|proxy_set_header) +(X-Infrared-User|X-Infrared-Github|[$]ext_(user|github)) ' 16
check extensions.yaml "back-office's locations send its own proxy secret" \
  '^      proxy_set_header X-Infrared-Proxy-Secret "__EXT_PROXY_SECRET_BACK_OFFICE__";$' 2
check extensions.yaml "field-notes', with none of its own, the shared one" '^      proxy_set_header X-Infrared-Proxy-Secret "__EXT_PROXY_SECRET__";$' 2
check extensions.yaml "every proxied location sends one proxy secret" '^      proxy_set_header X-Infrared-Proxy-Secret "__EXT_PROXY_SECRET[A-Z_]*__";$' 4
if [[ "$(ext_server extensions back-office)" == "__EXT_PROXY_SECRET_BACK_OFFICE__ __EXT_PROXY_SECRET_BACK_OFFICE__" &&
      "$(ext_server extensions field-notes)" == "__EXT_PROXY_SECRET__ __EXT_PROXY_SECRET__" ]]; then
  ok "each extension's locations, and no other's, carry its placeholder"
else bad "an extension's location carries another's proxy secret"; fi
check extensions.yaml "browser cookies never reach an extension" '^      proxy_set_header Cookie "";$' 4
check extensions.yaml "browser Authorization never reaches an extension" '^      proxy_set_header Authorization "";$' 4
check extensions.yaml "an extension's Set-Cookie never reaches the browser" '^      proxy_hide_header Set-Cookie;$' 4
check extensions.yaml "the /api/ proxy headers are repeated" '^      proxy_set_header (Host|X-Forwarded-Proto|X-Forwarded-Host|X-Forwarded-For|X-Forwarded-Prefix|Connection) ' 24
check extensions.yaml "no add_header, so the server's security headers apply" '^ +add_header ' 0
check extensions.yaml "UI mounts the ConfigMap read-only" '^            - mountPath: /etc/infrared-ui/extensions$' 1
check extensions.yaml "UI reads the shared proxy secret from its Secret" '^                  name: "infrared-ext-proxy"$' 1
check extensions.yaml "...and back-office's own from its own" '^                  name: "infrared-ext-proxy-back-office"$' 1
if [[ "$(ext_env extensions)" == "INFRARED_EXT_PROXY_SECRET=infrared-ext-proxy/secret INFRARED_EXT_PROXY_SECRET_BACK_OFFICE=infrared-ext-proxy-back-office/secret" ]]; then
  ok "the UI's proxy secrets: the shared one, then back-office's own, each from its Secret's key"
else bad "the UI's proxy secrets are $(ext_env extensions)"; fi
check extensions.yaml "the shared one is said to go to the extensions without their own" \
  '^            # Sent as X-Infrared-Proxy-Secret to the extensions without one of their own: field-notes\.$' 1
if [[ "$(yq 'select(.kind == "ConfigMap" and .metadata.name == "infrared-ui-extensions") | .data["extensions.json"]' "$out/extensions.yaml" |
      grep -cE 'EXT_PROXY|proxySecret|infrared-ext-proxy' || true)" == 0 ]]; then
  ok "extensions.json names no proxy secret, placeholder or Secret"
else bad "extensions.json names a proxy secret, its placeholder or its Secret"; fi
# Every extension on the shared secret renders what the chart rendered before
# each could have its own (scripts/compare-render.sh proves it byte for byte).
check extensions-shared.yaml "with the shared secret alone, every location sends it" \
  '^      proxy_set_header X-Infrared-Proxy-Secret "__EXT_PROXY_SECRET__";$' 4
if [[ "$(ext_env extensions-shared)" == "INFRARED_EXT_PROXY_SECRET=infrared-ext-proxy/secret" ]]; then
  ok "...and the UI reads it alone, as before"
else bad "with the shared secret alone, the UI's proxy secrets are $(ext_env extensions-shared)"; fi
check extensions-shared.yaml "...said to go to every extension, as before" '^            # Sent to every extension upstream as X-Infrared-Proxy-Secret\.$' 1
# Every extension on its own: no shared secret, in the env or in a location,
# even while ui.extensionsProxySecret still names one.
for f in extensions-own extensions-own-leftover; do
  if [[ "$(ext_env "$f")" == "INFRARED_EXT_PROXY_SECRET_BACK_OFFICE=infrared-ext-proxy-back-office/secret INFRARED_EXT_PROXY_SECRET_FIELD_NOTES=field-notes-proxy/value" &&
        "$(ext_server "$f" back-office)" == "__EXT_PROXY_SECRET_BACK_OFFICE__ __EXT_PROXY_SECRET_BACK_OFFICE__" &&
        "$(ext_server "$f" field-notes)" == "__EXT_PROXY_SECRET_FIELD_NOTES__ __EXT_PROXY_SECRET_FIELD_NOTES__" ]]; then
    ok "$f: each extension's own secret alone, from its Secret's key"
  else bad "$f: the UI's proxy secrets are $(ext_env "$f")"; fi
  check "$f.yaml" "$f: no shared proxy secret anywhere" '"__EXT_PROXY_SECRET__"|- name: INFRARED_EXT_PROXY_SECRET$' 0
done
check extensions.yaml "UI rolls when the ConfigMap changes" '^        checksum/extensions: [0-9a-f]{64}$' 1
# A badge (ADR 0020, its update of 2026-11-15): extensions.json carries it as
# set, its label trimmed, for the UI to ask through the extension's own
# location while the rollout flag extensionBadges is on. nginx's snippets are
# the same with one as without it.
support='ui.extensions[0].id=support,ui.extensions[0].title=Support,ui.extensions[0].icon=life-buoy,ui.extensions[0].upstream=support.support-prod.svc.cluster.local:80,ui.extensionsProxySecret.existingSecret=infrared-ext-proxy'
helm template infrared "$chart" -n infrared --set "$support" >"$out/extension-plain.yaml"
helm template infrared "$chart" -n infrared \
  --set "$support,ui.extensions[0].badge.path=/ext/support/v1/summary,ui.extensions[0].badge.field=needsPerson" \
  --set-string "ui.extensions[0].badge.label=  waiting for a person " >"$out/extension-badge.yaml"
ext_data() { yq -o json -I0 'select(.kind == "ConfigMap" and .metadata.name == "infrared-ui-extensions") | .data' "$out/$1.yaml"; }
check extensions.yaml "no badge in extensions.json unless one is set" '"badge"' 0
if [[ "$(ext_data extension-badge | jq -S -c '.["extensions.json"] | fromjson')" == \
  '[{"badge":{"field":"needsPerson","label":"waiting for a person","path":"/ext/support/v1/summary"},"entry":"/ext/support/ui/entry.js","icon":"life-buoy","id":"support","title":"Support"}]' ]]; then
  ok "extensions.json carries the badge as set, its label trimmed, beside the life-buoy icon"
else bad "extensions.json does not carry the badge as set"; fi
if [[ -n "$(ext_data extension-plain)" &&
  "$(ext_data extension-badge | jq -S -c 'del(.["extensions.json"])')" == "$(ext_data extension-plain | jq -S -c 'del(.["extensions.json"])')" ]]; then
  ok "a badge leaves http.conf and server.conf as they are"
else bad "a badge changed http.conf or server.conf"; fi
# A badge's alert (workspace TODO 676): extensions.json carries it inside the
# badge, its labels trimmed, for the UI's banner while the rollout flag
# extensionBanners is on; it asks nothing more, so nginx's snippets stay the same.
helm template infrared "$chart" -n infrared \
  --set "$support,ui.extensions[0].badge.path=/ext/support/v1/summary,ui.extensions[0].badge.field=needsPerson,ui.extensions[0].badge.alert.field=waiting" \
  --set-string "ui.extensions[0].badge.alert.label= conversations waiting for a reply in Support " \
  --set-string "ui.extensions[0].badge.alert.labelOne=conversation waiting for a reply in Support  " >"$out/extension-alert.yaml"
helm template infrared "$chart" -n infrared \
  --set "$support,ui.extensions[0].badge.path=/ext/support/v1/summary,ui.extensions[0].badge.field=needsPerson,ui.extensions[0].badge.alert.field=waiting" \
  --set-string "ui.extensions[0].badge.alert.label=conversations waiting" >"$out/extension-alert-plain.yaml"
check extension-badge.yaml "no alert in extensions.json unless one is set" '"alert"' 0
if [[ "$(ext_data extension-alert | jq -S -c '.["extensions.json"] | fromjson | .[0].badge')" == \
  '{"alert":{"field":"waiting","label":"conversations waiting for a reply in Support","labelOne":"conversation waiting for a reply in Support"},"field":"needsPerson","path":"/ext/support/v1/summary"}' ]]; then
  ok "extensions.json carries a badge's alert as set, inside the badge, its labels trimmed"
else bad "extensions.json does not carry the badge's alert as set"; fi
if [[ "$(ext_data extension-alert-plain | jq -S -c '.["extensions.json"] | fromjson | .[0].badge.alert')" == '{"field":"waiting","label":"conversations waiting"}' ]]; then
  ok "an alert without labelOne carries no labelOne"
else bad "an alert without labelOne carries one anyway"; fi
if [[ "$(ext_data extension-alert | jq -S -c 'del(.["extensions.json"])')" == "$(ext_data extension-plain | jq -S -c 'del(.["extensions.json"])')" ]]; then
  ok "an alert leaves http.conf and server.conf as they are"
else bad "an alert changed http.conf or server.conf"; fi
# An extension's simple (ADR 0076, item 1; ADR 0020, its update of 2026-11-30):
# extensions.json carries it only when it is true, for the UI's simple rail while
# the rollout flag simpleViewExtensions is on. Only the entry that sets it carries
# it, and nginx's snippets are the same with it as without.
helm template infrared "$chart" -n infrared --set "$support,ui.extensions[0].simple=true" >"$out/extension-simple.yaml"
helm template infrared "$chart" -n infrared --set "$support,ui.extensions[0].simple=false" >"$out/extension-simple-false.yaml"
# Two extensions, Support with a badge and Back Office on its own proxy secret, with simple on the first alone.
two=(--set "$support,ui.extensions[0].badge.path=/ext/support/v1/summary,ui.extensions[0].badge.field=needsPerson"
  --set "ui.extensions[1].id=back-office,ui.extensions[1].title=Back Office,ui.extensions[1].upstream=back-office.back-office-prod.svc.cluster.local:80"
  --set "ui.extensions[1].proxySecret.existingSecret=infrared-ext-proxy-back-office")
helm template infrared "$chart" -n infrared "${two[@]}" >"$out/extension-simple-none.yaml"
helm template infrared "$chart" -n infrared "${two[@]}" --set "ui.extensions[0].simple=true" >"$out/extension-simple-two.yaml"
check extensions.yaml "no simple in extensions.json unless an entry sets it" '"simple"' 0
check extension-simple-false.yaml "simple: false is not sent either" '"simple"' 0
if [[ "$(ext_data extension-simple | jq -S -c '.["extensions.json"] | fromjson')" == \
  '[{"entry":"/ext/support/ui/entry.js","icon":"life-buoy","id":"support","simple":true,"title":"Support"}]' ]]; then
  ok "extensions.json carries simple: true, as a boolean, beside the entry's own fields"
else bad "extensions.json does not carry simple: true as a boolean"; fi
if [[ "$(ext_data extension-simple-two | jq -S -c '.["extensions.json"] | fromjson | map({id, simple, badge: (.badge != null)})')" == \
  '[{"badge":true,"id":"support","simple":true},{"badge":false,"id":"back-office","simple":null}]' ]]; then
  ok "only the entry that sets simple carries it, its badge alongside"
else bad "extensions.json does not carry simple on the one entry that sets it"; fi
if [[ -n "$(ext_data extension-plain)" &&
  "$(ext_data extension-simple-false | jq -S -c '.["extensions.json"] | fromjson')" == "$(ext_data extension-plain | jq -S -c '.["extensions.json"] | fromjson')" ]]; then
  ok "simple: false renders extensions.json as no simple does"
else bad "simple: false changed extensions.json"; fi
for pair in extension-simple:extension-plain extension-simple-false:extension-plain extension-simple-two:extension-simple-none; do
  with="${pair%%:*}" without="${pair##*:}"
  if [[ -n "$(ext_data "$without")" &&
    "$(ext_data "$with" | jq -S -c 'del(.["extensions.json"])')" == "$(ext_data "$without" | jq -S -c 'del(.["extensions.json"])')" ]]; then
    ok "$with leaves http.conf and server.conf as $without has them"
  else bad "$with changed http.conf or server.conf"; fi
done
# refuse <description> <expected error> <helm template args...>: the render must fail with that error.
refuse() { # the text goes to grep by file, never as an argument: some name a credential's setting
  local desc="$1" want="$2"; shift 2
  if helm template infrared "$chart" -n infrared "$@" >/dev/null 2>"$out/refuse.log"; then bad "$desc (rendered)"
  elif grep -qF -f <(printf '%s\n' "$want") "$out/refuse.log"; then ok "$desc"
  else cat "$out/refuse.log"; bad "$desc (wrong error)"; fi
}
# The licence (license.key or license.existingSecret): the Secret the API and
# the operator read, rendered only from a licence passed with --set-file and
# kept like every Secret from values; or another Secret's name handed to both.
step "licence"
printf '  irl1.ci-payload.ci-signature\n\n' >"$out/ci-license"
helm template infrared "$chart" -n infrared --set-file "license.key=$out/ci-license" >"$out/license.yaml"
helm template infrared "$chart" -n infrared --set license.existingSecret=ci-license >"$out/license-existing.yaml"
check defaults.yaml "no licence Secret by default" '^  name: infrared-license$' 0
check defaults.yaml "no licence Secret name handed on by default" 'INFRARED_LICENSE_SECRET' 0
check license.yaml "license.key renders Secret infrared-license" '^  name: infrared-license$' 1
keeps="$(grep -cE '^    helm\.sh/resource-policy: keep$' "$out/defaults.yaml" || true)"
check license.yaml "the licence Secret is kept, like every Secret from values" '^    helm\.sh/resource-policy: keep$' "$((keeps + 1))"
if [[ "$(secret license infrared-license license)" == irl1.ci-payload.ci-signature ]]; then
  ok "the licence under key license, whitespace trimmed"
else bad "infrared-license's license is not the licence, trimmed"; fi
check license-existing.yaml "license.existingSecret renders no licence Secret" '^  name: infrared-license$' 0
check license-existing.yaml "license.existingSecret is handed to the API and the operator" '^            - name: INFRARED_LICENSE_SECRET$' 2
check license-existing.yaml "as the Secret's name" '^              value: "ci-license"$' 2
gcs_store=(--set "stores.enabled=true,stores.objectStore.provider=gcs,stores.objectStore.buckets.registry=acme-registry,stores.objectStore.buckets.media=acme-media")
refuse "an object store outside the cluster without the media bucket fails" \
  "stores.objectStore.provider gcs needs stores.objectStore.buckets.registry and stores.objectStore.buckets.media" \
  "${gcs_store[@]}" --set stores.objectStore.buckets.media=
refuse "...and without the registry bucket" \
  "stores.objectStore.provider gcs needs stores.objectStore.buckets.registry and stores.objectStore.buckets.media" \
  "${gcs_store[@]}" --set stores.objectStore.buckets.registry=
refuse "...and without the stores" "stores.objectStore.provider needs stores.enabled" "${gcs_store[@]}" --set stores.enabled=false
refuse "...and with summaryvideo.store both" "summaryvideo.store both copies between" "${gcs_store[@]}" --set summaryvideo.store=both
refuse "...and with an archive of the Postgres it has not" "backup.postgres.archive archives the platform's Postgres" \
  "${gcs_store[@]}" --set backup.postgres.archive=true
refuse "...and with the stores' org layout, a move inside SeaweedFS" "stores.orgLayout.enabled and stores.policies.enabled move and delete files in SeaweedFS" \
  "${gcs_store[@]}" --set stores.orgLayout.enabled=true
refuse "...and with the agents on Agent Substrate, which is left out" "runner.actors.enabled runs agents on Agent Substrate" \
  "${gcs_store[@]}" --set runner.actors.enabled=true
refuse "a provider the chart does not know fails" "value must be one of" "${gcs_store[@]}" --set stores.objectStore.provider=s3
refuse "summaryvideo.storage.mount false fails while the volume keeps the media" \
  "summaryvideo.storage.mount false leaves the API without its media volume, and summaryvideo.store volume keeps" \
  --set summaryvideo.storage.mount=false
refuse "summaryvideo.storage.mount false fails while both keep them" \
  "summaryvideo.storage.mount false leaves the API without its media volume, and summaryvideo.store both keeps" \
  --set summaryvideo.storage.mount=false,stores.enabled=true,summaryvideo.store=both
refuse "license.key with license.existingSecret fails" "license.key and license.existingSecret are two places for the licence" \
  --set-file "license.key=$out/ci-license" --set license.existingSecret=ci-license
refuse "a license.key that is not a licence fails" "license.key is not an Infrared licence" --set license.key=not-a-licence
refuse "mcp.sharedEndpoint.public takes true or false alone" "/mcp/sharedEndpoint/public': got string, want boolean" --set-string mcp.sharedEndpoint.public=yes
refuse "runner.stepMCPCredentials.enabled takes true or false alone" "/runner/stepMCPCredentials/enabled': got string, want boolean" \
  --set-string runner.stepMCPCredentials.enabled=yes
refuse "runner.anthropicFederation.enabled without its organization fails" \
  "runner.anthropicFederation.enabled needs runner.anthropicFederation.organizationID" --set runner.anthropicFederation.enabled=true
refuse "runner.anthropicFederation.organizationID takes an ID, not words" "/runner/anthropicFederation/organizationID'" \
  --set runner.anthropicFederation.enabled=true --set "runner.anthropicFederation.organizationID=an org"
refuse "runner.stepMCPCredentials takes enabled alone" "additional properties 'perStep' not allowed" --set runner.stepMCPCredentials.perStep=true
refuse "runner.mcpToolsListed.required takes true or false alone" "/runner/mcpToolsListed/required': got string, want boolean" \
  --set-string runner.mcpToolsListed.required=yes
refuse "runner.mcpToolsListed takes required alone" "additional properties 'enabled' not allowed" --set runner.mcpToolsListed.enabled=true
refuse "runner.mcpServers: a server needs its tools" "/runner/mcpServers/logs': missing property 'tools'" \
  --set runner.mcpServers.logs.url=https://mcp.example.com/mcp --set runner.mcpServers.logs.existingSecret=s
refuse "runner.mcpServers: no tool by a wildcard" "/runner/mcpServers/observability/tools/0'" "${mcp_server[@]}" \
  --set 'runner.mcpServers.observability.tools={view_*}'
refuse "runner.mcpServers: no plain http" "/runner/mcpServers/observability/url'" "${mcp_server[@]}" \
  --set runner.mcpServers.observability.url=http://mcp.example.com/mcp
refuse "runner.mcpServers: no key in the address" "/runner/mcpServers/observability/url'" "${mcp_server[@]}" \
  --set 'runner.mcpServers.observability.url=https://mcp.example.com/mcp?key=k'
refuse "runner.mcpServers: no token as a value" "additional properties 'token' not allowed" "${mcp_server[@]}" \
  --set runner.mcpServers.observability.token=t
refuse "runner.mcpServers: none of Infrared's own names" "invalid propertyName 'infrared'" \
  --set runner.mcpServers.infrared.url=https://mcp.example.com/mcp --set runner.mcpServers.infrared.existingSecret=s \
  --set 'runner.mcpServers.infrared.tools={a}'
refuse "runner.giteaStepsUser.enabled takes true or false alone" "/runner/giteaStepsUser/enabled': got string, want boolean" \
  --set-string runner.giteaStepsUser.enabled=yes
refuse "runner.giteaStepsUser takes enabled alone" "additional properties 'perOrg' not allowed" --set runner.giteaStepsUser.perOrg=true
refuse "operator.giteaReviewUser.enabled takes true or false alone" "/operator/giteaReviewUser/enabled': got string, want boolean" \
  --set-string operator.giteaReviewUser.enabled=yes
refuse "operator.giteaReviewUser takes enabled alone" "additional properties 'user' not allowed" --set operator.giteaReviewUser.user=someone
refuse "operator.supportResearch without operator.supportDesk fails" "operator.supportResearch needs operator.supportDesk" \
  --set operator.supportResearch=true
refuse "operator.supportFixes without operator.supportResearch fails" "operator.supportFixes needs operator.supportResearch" \
  --set operator.supportDesk=true,operator.supportFixes=true
refuse "operator.supportSettle without operator.supportResearch fails" "operator.supportSettle needs operator.supportResearch" \
  --set operator.supportDesk=true,operator.supportSettle=true

ext='ui.extensions[0].id=back-office,ui.extensions[0].title=Back Office,ui.extensions[0].upstream=back-office.back-office.svc.cluster.local:8080'
refuse "an extension with no proxy secret fails" '"back-office" has no proxy secret: name a Secret of its own' --set "$ext"
# Each extension's proxy secret is its own (C30): never another's, never the shared one.
second='ui.extensions[1].id=field-notes,ui.extensions[1].title=Field notes,ui.extensions[1].upstream=field-notes.tools.svc.cluster.local:9090'
refuse "two extensions naming one Secret's key fail" \
  '"back-office" and "field-notes" name the same proxy secret (Secret "same-proxy", key "secret")' \
  --set "$ext,$second,ui.extensions[0].proxySecret.existingSecret=same-proxy,ui.extensions[1].proxySecret.existingSecret=same-proxy"
refuse "an extension's own naming the shared Secret's key fails" \
  'the proxySecret of "back-office" is the shared ui.extensionsProxySecret'"'"'s (Secret "infrared-ext-proxy", key "secret")' \
  --set "$ext,ui.extensions[0].proxySecret.existingSecret=infrared-ext-proxy,ui.extensionsProxySecret.existingSecret=infrared-ext-proxy"
refuse "with one extension on its own, another without fails while no shared one is named" '"field-notes" has no proxy secret' \
  --set "$ext,$second,ui.extensions[0].proxySecret.existingSecret=infrared-ext-proxy-back-office"
refuse "a proxySecret without existingSecret fails" "at '/ui/extensions/0/proxySecret': missing property 'existingSecret'" \
  --set "$ext,ui.extensions[0].proxySecret.key=secret"
refuse "a proxySecret naming no Secret fails" "/ui/extensions/0/proxySecret/existingSecret" \
  --set "$ext,ui.extensions[0].proxySecret.existingSecret=Not_A_Secret"
refuse "a proxySecret key a Secret cannot hold fails" "/ui/extensions/0/proxySecret/key" \
  --set "$ext,ui.extensions[0].proxySecret.existingSecret=x" --set-string "ui.extensions[0].proxySecret.key=a/b"
refuse "a proxySecret's unknown key fails" "at '/ui/extensions/0/proxySecret': additional properties 'value' not allowed" \
  --set "$ext,ui.extensions[0].proxySecret.existingSecret=x,ui.extensions[0].proxySecret.value=x"
refuse "a bucket key with Google Cloud Storage fails" "Google Cloud Storage (backup.endpoint https://storage.googleapis.com) takes none" \
  "${install_gcs[@]}" "${backup_key[@]}"
refuse "Barman's archive with Google Cloud Storage fails" "backup.postgres.archive is not offered with Google Cloud Storage yet" \
  "${install_gcs[@]}" "${gitea[@]}" "${backups[@]}" --set backup.postgres.archive=true
refuse "an upstream that is not an FQDN fails" "/ui/extensions/0/upstream" \
  --set "$ext,ui.extensions[0].upstream=back-office:8080,ui.extensionsProxySecret.existingSecret=x"
refuse "a duplicate extension id fails" 'id "back-office" is listed more than once' \
  --set "$ext,ui.extensions[1].id=back-office,ui.extensions[1].title=Again,ui.extensions[1].upstream=a.b.svc:80,ui.extensionsProxySecret.existingSecret=x"
# A badge's path is the extension's own: under one of its paths, never another
# extension's, and with no query or dot segment for the browser to resolve.
badge="$ext,ui.extensionsProxySecret.existingSecret=x,ui.extensions[0].badge.field=due"
refuse "a badge under none of the extension's paths fails" \
  'badge path "/ext/back-office/admin/summary" of "back-office" is under none of its paths (/ext/back-office/v1/, /ext/back-office/ui/)' \
  --set "$badge,ui.extensions[0].badge.path=/ext/back-office/admin/summary"
refuse "a badge under another extension's id fails" 'badge path "/ext/field-notes/v1/summary" of "back-office" is under none of its paths' \
  --set "$badge,ui.extensions[0].badge.path=/ext/field-notes/v1/summary"
refuse "a badge path with a dot segment fails" "/ui/extensions/0/badge/path" \
  --set "$badge,ui.extensions[0].badge.path=/ext/back-office/v1/../admin"
refuse "a badge path with a query fails" "/ui/extensions/0/badge/path" \
  --set "$badge,ui.extensions[0].badge.path=/ext/back-office/v1/summary?all=1"
refuse "a badge without a field fails" "missing property 'field'" \
  --set "$ext,ui.extensionsProxySecret.existingSecret=x,ui.extensions[0].badge.path=/ext/back-office/v1/summary"
refuse "a badge's blank label fails" "/ui/extensions/0/badge/label" \
  --set "$badge,ui.extensions[0].badge.path=/ext/back-office/v1/summary" --set-string "ui.extensions[0].badge.label=   "
# An alert takes its field and words and nothing else: the UI writes no words of
# its own for an extension (ADR 0020).
alert="$badge,ui.extensions[0].badge.path=/ext/back-office/v1/summary,ui.extensions[0].badge.alert.field=overdue"
refuse "an alert's unknown key fails" "at '/ui/extensions/0/badge/alert': additional properties 'href' not allowed" \
  --set "$alert,ui.extensions[0].badge.alert.label=overdue,ui.extensions[0].badge.alert.href=/x/back-office/"
refuse "an alert without a label fails" "at '/ui/extensions/0/badge/alert': missing property 'label'" --set "$alert"
refuse "an alert without a field fails" "at '/ui/extensions/0/badge/alert': missing property 'field'" \
  --set "$badge,ui.extensions[0].badge.path=/ext/back-office/v1/summary,ui.extensions[0].badge.alert.label=overdue"
refuse "an alert's blank label fails" "/ui/extensions/0/badge/alert/label" --set "$alert" --set-string "ui.extensions[0].badge.alert.label=   "
refuse "an alert's blank labelOne fails" "/ui/extensions/0/badge/alert/labelOne" \
  --set "$alert,ui.extensions[0].badge.alert.label=overdue" --set-string "ui.extensions[0].badge.alert.labelOne= "
refuse "an alert's field that is not an identifier fails" "/ui/extensions/0/badge/alert/field" \
  --set "$badge,ui.extensions[0].badge.path=/ext/back-office/v1/summary,ui.extensions[0].badge.alert.label=overdue" \
  --set-string "ui.extensions[0].badge.alert.field=over.due"
refuse "an icon outside the set fails" "/ui/extensions/0/icon" \
  --set "$ext,ui.extensionsProxySecret.existingSecret=x,ui.extensions[0].icon=lifebuoy"
# simple is a boolean: a word the UI would have to guess at is refused, never passed on.
refuse "a simple that is a word fails" "/ui/extensions/0/simple" \
  --set "$ext,ui.extensionsProxySecret.existingSecret=x" --set-string "ui.extensions[0].simple=yes"
refuse "a simple that is a string of true fails" "/ui/extensions/0/simple" \
  --set "$ext,ui.extensionsProxySecret.existingSecret=x" --set-string "ui.extensions[0].simple=true"
refuse "an empty golangci-lint image fails" "at '/runner/golangciLintImage'" --set runner.golangciLintImage=
refuse "a browser image without a digest fails" "at '/runner/e2eImage'" --set runner.e2eImage=mcr.microsoft.com/playwright:v1.64.0-noble
# The metrics store's size, as the operator takes it: a whole number above zero
# of Mi, Gi or Ti. No space would turn the claim off; a fraction or a decimal
# unit is no size of a disk.
refuse "a metrics store of no space fails" "at '/operator/metricsStorage'" --set-string operator.metricsStorage=0Gi
refuse "a metrics store size with a fraction fails" "at '/operator/metricsStorage'" --set-string operator.metricsStorage=1.5Gi
refuse "a metrics store size in a decimal unit fails" "at '/operator/metricsStorage'" --set-string operator.metricsStorage=40G
refuse "a metrics store size without a unit fails" "at '/operator/metricsStorage'" --set-string operator.metricsStorage=40
refuse "an edge other than traefik or gateway fails" "at '/installation/edge'" --set installation.edge=nginx
refuse "previews without a signInURL fail" "missing property 'signInURL'" --set installation.previews.domain=preview.example.com
refuse "a signInURL that is not https fails" "at '/installation/previews/signInURL'" \
  --set installation.previews.domain=preview.example.com,installation.previews.signInURL=http://infrared.example.com
refuse "a domainTokenKey that is no Secret's key fails" "at '/installation/previews/domainTokenKey'" \
  --set installation.previews.domain=preview.example.com,installation.previews.signInURL=https://infrared.example.com \
  --set installation.previews.domainTokenKey=tokens/cloudflare
refuse "a domainTokenKey no Secret takes fails" "at '/installation/previews/domainTokenKey'" \
  --set installation.previews.domain=preview.example.com,installation.previews.signInURL=https://infrared.example.com \
  --set-string installation.previews.domainTokenKey=..
# The tunnel (ADR 0064): its id a lower-case UUID and required, its key a
# Secret's; a credentials file that is no JSON object with a TunnelID, or
# another tunnel's, and a credentials key the chart does not write, each
# refused without the file in the message.
refuse "a tunnel id that is no lower-case UUID fails" "at '/installation/tunnel/id'" \
  --set installation.tunnel.id=6FF42AE2-765D-4ADF-8112-31C55C1551EF
refuse "a tunnel id that is its name fails" "at '/installation/tunnel/id'" --set installation.tunnel.id=saas2
refuse "a tunnel without an id fails" "missing property 'id'" --set installation.tunnel.credentialsKey=cloudflare-tunnel-credentials
refuse "a tunnel's credentialsKey that is no Secret's key fails" "at '/installation/tunnel/credentialsKey'" \
  --set installation.tunnel.id="$tunnel_id" --set installation.tunnel.credentialsKey=tokens/tunnel
refuse "a tunnel's credentialsKey no Secret takes fails" "at '/installation/tunnel/credentialsKey'" \
  --set installation.tunnel.id="$tunnel_id" --set-string installation.tunnel.credentialsKey=..
# Beside the nodes' own ports (ADR 0090): a mode of only, beside or empty, and
# publish with beside alone; the private sign-in a bool.
refuse "a tunnel mode of neither only nor beside fails" "at '/installation/tunnel/mode'" \
  --set installation.tunnel.id="$tunnel_id" --set installation.tunnel.mode=both
refuse "publish without a tunnel mode fails" "at '/installation/tunnel': missing property 'mode'" \
  --set installation.tunnel.id="$tunnel_id" --set installation.tunnel.publish=true
refuse "publish with mode only fails" "at '/installation/tunnel/mode': value must be 'beside'" \
  --set installation.tunnel.id="$tunnel_id" --set installation.tunnel.mode=only --set installation.tunnel.publish=true
refuse "a private sign-in that is no bool fails" "at '/installation/previews/signInPrivate'" \
  --set installation.previews.domain=preview.example.com,installation.previews.signInURL=https://infrared.example.com \
  --set-string installation.previews.signInPrivate=yes
refuse "org labels that are no bool fail" "at '/installation/previews/orgLabels'" \
  --set installation.previews.domain=preview.example.com,installation.previews.signInURL=https://infrared.example.com \
  --set-string installation.previews.orgLabels=yes
# The tunnel's hostnames (ADR 0090): lower-case DNS names with no wildcard,
# each once, at most 100, as the CRD takes them.
refuse "a tunnel hostname in capitals fails" "at '/installation/tunnel/hostnames/0'" \
  --set installation.tunnel.id="$tunnel_id" --set 'installation.tunnel.hostnames={Support.darkshift.io}'
refuse "a wildcard tunnel hostname fails" "at '/installation/tunnel/hostnames/0'" \
  --set installation.tunnel.id="$tunnel_id" --set 'installation.tunnel.hostnames={*.darkshift.io}'
refuse "a tunnel hostname of one label fails" "at '/installation/tunnel/hostnames/0'" \
  --set installation.tunnel.id="$tunnel_id" --set 'installation.tunnel.hostnames={localhost}'
refuse "a tunnel hostname listed twice fails" "at '/installation/tunnel/hostnames'" \
  --set installation.tunnel.id="$tunnel_id" --set 'installation.tunnel.hostnames={hooks.darkshift.io,hooks.darkshift.io}'
refuse "more than 100 tunnel hostnames fail" "at '/installation/tunnel/hostnames'" \
  --set installation.tunnel.id="$tunnel_id" --set "installation.tunnel.hostnames={$(printf 'h%d.example.com,' $(seq 1 100))h101.example.com}"
refuse "tunnel hostnames that are no list fail" "at '/installation/tunnel/hostnames'" \
  --set installation.tunnel.id="$tunnel_id" --set installation.tunnel.hostnames=hooks.darkshift.io
printf 'ci-not-json\n' >"$out/ci-tunnel-not-json"
printf '{"AccountTag":"ci-account","TunnelSecret":"ci-tunnel-secret="}\n' >"$out/ci-tunnel-no-id"
printf '{"AccountTag":"ci-account","TunnelSecret":"ci-tunnel-secret=","TunnelID":"0b2a7a51-1c39-4d4e-9b0e-2f6a31e4c7d8"}\n' \
  >"$out/ci-tunnel-other"
: >"$out/tunnel-refusals.log"
refuse "tunnel credentials that are no JSON fail" "a JSON object with its TunnelID" \
  --set-file "platformTokens.cloudflareTunnelCredentials=$out/ci-tunnel-not-json"
cat "$out/refuse.log" >>"$out/tunnel-refusals.log"
refuse "tunnel credentials without a TunnelID fail" "a JSON object with its TunnelID" \
  --set-file "platformTokens.cloudflareTunnelCredentials=$out/ci-tunnel-no-id"
cat "$out/refuse.log" >>"$out/tunnel-refusals.log"
refuse "another tunnel's credentials fail" "is another tunnel's" --set installation.tunnel.id="$tunnel_id" \
  --set-file "platformTokens.cloudflareTunnelCredentials=$out/ci-tunnel-other"
cat "$out/refuse.log" >>"$out/tunnel-refusals.log"
refuse "the tunnel's credentials under a key installation.tunnel.credentialsKey does not name fail" "does not name" \
  --set installation.tunnel.id="$tunnel_id" --set installation.tunnel.credentialsKey=tunnel-saas2 "${tunnel_credentials[@]}"
cat "$out/refuse.log" >>"$out/tunnel-refusals.log"
if [ -s "$out/tunnel-refusals.log" ] && ! grep -q 'ci-not-json\|ci-tunnel-secret\|ci-account' "$out/tunnel-refusals.log"; then
  ok "a refused tunnel credentials file is never printed"
else bad "a refused tunnel credentials file is printed, or nothing was refused"; fi
refuse "a template version that is a branch fails" "at '/gitops/templateVersion'" --set gitops.templateVersion=main
refuse "a short commit SHA fails" "at '/gitops/templateVersion'" --set gitops.templateVersion=0123456
refuse "imageCredentials without imagePullSecrets fail" "imageCredentials needs imagePullSecrets[0].name" \
  --set imageCredentials.username=u,imageCredentials.password=p
refuse "a username without a password fails" "imageCredentials needs both username and password" \
  --set 'imageCredentials.username=u,imagePullSecrets[0].name=ghcr-pull'
refuse "platform tokens under another Secret name fail" "at '/platformTokens/existingSecret'" \
  --set platformTokens.existingSecret=other
refuse "a backup key ID without its secret fails" "platformTokens.backupAccessKeyId and platformTokens.backupSecretAccessKey go together" \
  --set-file "platformTokens.backupAccessKeyId=$out/ci-backup-key-id"
refuse "a backup secret without its key ID fails" "platformTokens.backupAccessKeyId and platformTokens.backupSecretAccessKey go together" \
  --set-file "platformTokens.backupSecretAccessKey=$out/ci-backup-secret"
refuse "a backup bucket without its endpoint and region fails" "at '/backup'" --set backup.bucket=ci-backup
refuse "a backup endpoint over http fails" "at '/backup/endpoint'" \
  --set backup.bucket=ci-backup,backup.endpoint=http://backup.example.com,backup.region=us-east-1
refuse "a backup endpoint with a path fails" "at '/backup/endpoint'" \
  --set backup.bucket=ci-backup,backup.endpoint=https://backup.example.com/ci,backup.region=us-east-1
refuse "a bucket name in capitals fails" "at '/backup/bucket'" \
  --set backup.bucket=CI-Backup,backup.endpoint=https://backup.example.com,backup.region=us-east-1
refuse "stores.enabled as a string fails" "at '/stores/enabled'" --set-string stores.enabled=true
refuse "stores.singleNode as a string fails" "at '/stores/singleNode'" --set-string stores.singleNode=true
refuse "operator.followUps as a string fails" "at '/operator/followUps'" --set-string operator.followUps=true
refuse "operator.readOrgRepos as a string fails" "at '/operator/readOrgRepos'" --set-string operator.readOrgRepos=true
refuse "operator.supersedeWaitingRuns as a string fails" "at '/operator/supersedeWaitingRuns'" --set-string operator.supersedeWaitingRuns=true
refuse "operator.deadLetterExpiry as a string fails" "at '/operator/deadLetterExpiry'" --set-string operator.deadLetterExpiry=true
refuse "operator.agentIssuesSkipTriage as a string fails" "at '/operator/agentIssuesSkipTriage'" --set-string operator.agentIssuesSkipTriage=true
refuse "operator.agentGate as a string fails" "at '/operator/agentGate'" --set-string operator.agentGate=true
refuse "operator.approveWithoutReview as a string fails" "at '/operator/approveWithoutReview'" --set-string operator.approveWithoutReview=true
refuse "operator.giteaGoModules as a string fails" "at '/operator/giteaGoModules'" --set-string operator.giteaGoModules=true
refuse "stores.orgLayout.enabled as a string fails" "at '/stores/orgLayout/enabled'" --set-string stores.orgLayout.enabled=true
refuse "a window that is not a time in RFC 3339 fails" "at '/stores/orgLayout/window'" --set stores.orgLayout.window=tonight
refuse "a window without its offset fails" "at '/stores/orgLayout/window'" --set stores.orgLayout.window=2026-11-20T03:00:00
refuse "the storage policies without the layout fail" "stores.policies.enabled needs stores.orgLayout.enabled" \
  --set stores.enabled=true,stores.policies.enabled=true
refuse "a media store the chart does not name fails" "at '/summaryvideo/store'" --set summaryvideo.store=bucket
refuse "summaryvideo.store both without the stores fails" "summaryvideo.store both keeps the videos and pictures in the stores' bucket media, which needs stores.enabled" \
  --set summaryvideo.store=both
refuse "summaryvideo.store objectStore without summary videos fails" "summaryvideo.enabled is false" \
  --set stores.enabled=true,summaryvideo.store=objectStore,summaryvideo.enabled=false
refuse "operator.moveIssueToHydratedRepo as a string fails" "at '/operator/moveIssueToHydratedRepo'" --set-string operator.moveIssueToHydratedRepo=true
refuse "security.evidence.enabled as a string fails" "at '/security/evidence/enabled'" --set-string security.evidence.enabled=true
refuse "a producer image not pinned by digest fails" "at '/security/evidence/images/syft'" --set security.evidence.images.syft=anchore/syft:latest
refuse "security.evidence.platform.enabled as a string fails" "at '/security/evidence/platform/enabled'" \
  --set-string security.evidence.platform.enabled=true
refuse "security.evidence.retry.enabled as a string fails" "at '/security/evidence/retry/enabled'" \
  --set-string security.evidence.retry.enabled=true
refuse "security.evidence.grypeCopy.enabled as a string fails" "at '/security/evidence/grypeCopy/enabled'" \
  --set-string security.evidence.grypeCopy.enabled=true
refuse "a component left out twice fails" "at '/components/disabled'" --set 'components.disabled={infisical,infisical}'
refuse "a component name in capitals fails" "at '/components/disabled/0'" --set 'components.disabled={Infisical}'
refuse "gitea.enabled as a string fails" "at '/gitea/enabled'" --set-string gitea.enabled=true
refuse "Gitea's admin Secret under another name fails" "at '/giteaAdmin/existingSecret'" --set giteaAdmin.existingSecret=other
refuse "Gitea reading its admin from another Secret fails" "at '/gitea/gitea/admin/existingSecret'" \
  --set gitea.enabled=true,gitea.gitea.admin.existingSecret=other
refuse "Gitea under another name than gitea-http fails" "at '/gitea/fullnameOverride'" --set gitea.fullnameOverride=forge
refuse "a volume size that is not a quantity fails" "at '/gitea/persistence/size'" --set gitea.persistence.size=10
refuse "a registry address with a scheme fails" "at '/registry/address'" --set registry.address=http://10.43.0.50:5000
refuse "a registry address with a path fails" "at '/registry/address'" --set registry.address=10.43.0.50:5000/acme
refuse "a recipient that is not an age key fails" "at '/backup/recipients/0'" --set 'backup.recipients[0]=ssh-ed25519'
refuse "a backup schedule of six fields fails" "at '/backup/schedule'" --set-string 'backup.schedule=0 5 * * * *'
refuse "a mirror schedule of six fields fails" "at '/backup/mirror/schedule'" --set-string 'backup.mirror.schedule=0 17 * * * *'
refuse "a retention in hours fails" "at '/backup/retention'" --set backup.retention=168h
refuse "a prefix with a slash fails" "at '/backup/prefix'" \
  --set backup.bucket=ci-backup,backup.endpoint=https://backup.example.com,backup.region=us-east-1,backup.prefix=ci/mgmt
refuse "a prefix without the bucket fails" "at '/backup/bucket'" --set backup.prefix=ci-mgmt
refuse "postgres.archive as a string fails" "at '/backup/postgres/archive'" --set-string backup.postgres.archive=true
refuse "the copies values are gone: the backup values take them" "'copies'" --set "copies.recipients[0]=$recipient"
refuse "Zot keeping more than 1000 newest tags fails" "at '/registry/retention/keepNewest'" --set registry.retention.keepNewest=1001
refuse "a restore time that is not UTC fails" "at '/restore/from'" --set restore.from=2026-10-03T05:00:00+02:00
refuse "a restore point that is not a backup's stamp fails" "at '/restore/point'" --set restore.point=2026-10-06T01:05:00Z
refuse "a restore by both a point and a time fails" "restore.point and restore.from both name the backup to restore" \
  -f "$chart/ci/install-values.yaml" "${restore[@]}" --set restore.point=20261006T010500Z
refuse "a restore without the stores fails" "restore.enabled needs stores.enabled" --set restore.enabled=true
refuse "a restore without a backup bucket fails" "restore.enabled needs backup.bucket" --set restore.enabled=true,stores.enabled=true
refuse "a restore with Gitea running fails" "needs --set gitea.replicaCount=0" -f "$chart/ci/install-values.yaml" -f "$chart/ci/gitea-values.yaml" --set restore.enabled=true
# The code index on the default registry (Artifact Registry, since 0.1.0-alpha.146) renders, and the
# default registry is handed to the operator: the template names the code index's image by it.
helm template infrared "$chart" -n infrared -f "$chart/ci/code-index-values.yaml" >"$out/code-index-default.yaml"
check code-index-default.yaml "the code index on the default registry hands that registry to the operator" \
  'value: "us-central1-docker\.pkg\.dev/darkshift-preprod/infrared"$' 1
refuse "the code index without a pin fails" "codeIndex.enabled needs codeIndex.image.tag or codeIndex.image.digest" \
  -f "$chart/ci/ghcr-values.yaml" --set codeIndex.enabled=true,codeIndex.image.tag=,codeIndex.image.digest=
refuse "a code index digest that is not sha256 fails" "at '/codeIndex/image/digest'" \
  -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/code-index-values.yaml" --set codeIndex.image.digest=sha256:abc
refuse "codeIndex.enabled as a string fails" "at '/codeIndex/enabled'" --set-string codeIndex.enabled=true
refuse "the code index without its record fails where the tokens render" "codeIndex.enabled needs codeIndex.knowledge.url" \
  "${install[@]}" -f "$chart/ci/code-index-values.yaml" --set codeIndex.knowledge.url=
refuse "a knowledge URL that is not https:// or http:// fails" "at '/codeIndex/knowledge/url'" \
  --set codeIndex.knowledge.url=git@github.com:example-org/knowledge.git
refuse "a knowledge ref the code index refuses fails" "at '/codeIndex/knowledge/ref'" --set codeIndex.knowledge.ref=-x
refuse "the code index's App without its private key fails" "go together, the code index's GitHub App" \
  -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/code-index-values.yaml" \
  --set-file "platformTokens.codeIndexGithubAppId=$out/ci-app-id" --set-file "platformTokens.codeIndexGithubAppInstallationId=$out/ci-app-installation-id"
refuse "the code index's private key alone fails" "go together, the code index's GitHub App" \
  -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/code-index-values.yaml" --set-file "platformTokens.codeIndexGithubAppPrivateKey=$out/ci-app-key"
refuse "the code index's App without the code index fails" "they need codeIndex.enabled" "${install[@]}" "${app_key[@]}"
# (helm applies --set-file after --set-string, so the ID is not passed by file here)
refuse "an App ID that is not a number fails" "are numbers" \
  -f "$chart/ci/ghcr-values.yaml" -f "$chart/ci/code-index-values.yaml" --set-string platformTokens.codeIndexGithubAppId=app \
  --set-file "platformTokens.codeIndexGithubAppInstallationId=$out/ci-app-installation-id" --set-file "platformTokens.codeIndexGithubAppPrivateKey=$out/ci-app-key"
refuse "an App ID given as a YAML number fails" "at '/platformTokens/codeIndexGithubAppId'" --set platformTokens.codeIndexGithubAppId=5116570
refuse "the registry token beside a pull secret fails" "leave imagePullSecrets and imageCredentials empty" \
  -f "$chart/ci/registry-token-values.yaml" --set 'imagePullSecrets[0].name=ghcr-pull'
refuse "the registry token beside imageCredentials fails" "leave imagePullSecrets and imageCredentials empty" \
  -f "$chart/ci/registry-token-values.yaml" --set imageCredentials.username=ci-reader
refuse "the registry token with images on another registry fails" "but image.registry is on ghcr.io" \
  -f "$chart/ci/registry-token-values.yaml" --set image.registry=ghcr.io/darkshiftio,registryToken.registry=us-central1-docker.pkg.dev
refuse "the registry token with the chart on another registry fails" "but gitops.chartRepository is on ghcr.io" \
  -f "$chart/ci/registry-token-values.yaml" --set gitops.chartRepository=ghcr.io/darkshiftio/charts
refuse "a registry token for a user, not a service account, fails" "at '/registryToken/gcpServiceAccount'" \
  --set registryToken.gcpServiceAccount=someone@example.com
refuse "a registry token's registry with a path fails" "at '/registryToken/registry'" \
  -f "$chart/ci/registry-token-values.yaml" --set registryToken.registry=us-central1-docker.pkg.dev/darkshift-preprod
refuse "the token Job's image without a digest fails" "at '/registryToken/image'" --set registryToken.image=docker.io/alpine/k8s:1.37.0
refuse "a chart repository with oci:// fails" "at '/gitops/chartRepository'" \
  --set gitops.chartRepository=oci://us-central1-docker.pkg.dev/darkshift-preprod/infrared/charts
refuse "a cloud other than gcp or aws fails" "at '/cloud'" --set cloud=azure
refuse "both kinds of registry token fail" "two kinds of registry token: set one" \
  -f "$chart/ci/registry-token-values.yaml" --set registryToken.aws.region=us-east-1
refuse "an ECR token for Artifact Registry's images fails" "but its registry is us-central1-docker.pkg.dev" \
  --set registryToken.aws.region=us-east-1
refuse "an ECR token in another region than the registry fails" "registryToken.aws is for ECR in us-west-2" \
  -f "$chart/ci/aws-values.yaml" --set registryToken.aws.region=us-west-2
refuse "an IRSA role without a region fails" "need registryToken.aws.region" \
  --set registryToken.aws.roleArn=arn:aws:iam::977456087177:role/ci-registry-reader
refuse "an IRSA role that is not a role ARN fails" "at '/registryToken/aws/roleArn'" \
  -f "$chart/ci/aws-values.yaml" --set registryToken.aws.roleArn=ci-registry-reader
refuse "an ECR region that is not a region fails" "at '/registryToken/aws/region'" --set cloud=aws,registryToken.aws.region=east
# api.flags (ADR 0058): a flag's key is camelCase with no dots, and its value a
# string, a bool or an integer, which the template writes as a string (an
# integer through int64: the schema lets no fraction through, so none is cut).
refuse "a flag's key with a dot fails" "invalid propertyName 'sign.in'" --set-json 'api.flags={"sign.in":"x"}'
refuse "a flag that is a map fails" "at '/api/flags/notice': got object" --set api.flags.notice.text=x
refuse "a flag with a fraction fails" "at '/api/flags/ratio': got number" --set-json 'api.flags={"ratio":1.5}'

# The registry token (a Google install): a ServiceAccount bound to the Google
# service account, a Role on its one Secret, the first token at the install and
# a CronJob every 30 minutes, and that Secret as the install's pull secret, with
# the operator told where Substrate's images and the chart come from.
gsa=registry-reader@darkshift-preprod.iam.gserviceaccount.com
for f in registry-token registry-token-adopted; do
  has "$f.env" "$f: registry-token is the pull secret handed to the operator" 'INFRARED_IMAGE_PULL_SECRET="registry-token"'
  has "$f.env" "$f: the token's account and registry handed to the operator, as JSON" \
    "INFRARED_REGISTRY_TOKEN=\"{\\\"gcpServiceAccount\\\":\\\"$gsa\\\",\\\"registry\\\":\\\"us-central1-docker.pkg.dev\\\"}\""
  has "$f.env" "$f: Substrate's images from beside Infrared's own" \
    'INFRARED_SUBSTRATE_REGISTRY="us-central1-docker.pkg.dev/darkshift-preprod/infrared/substrate"'
  has "$f.env" "$f: the chart's repository handed to the operator" \
    'INFRARED_CHART_REPO="us-central1-docker.pkg.dev/darkshift-preprod/infrared/charts"'
  check "$f.yaml" "$f: no pod names a pull secret: the nodes pull as their own account" 'imagePullSecrets:' 0
  check "$f.yaml" "$f: the chart renders no pull Secret: the Job writes it" '^type: kubernetes\.io/dockerconfigjson$' 0
  sa="$(obj "$f" ServiceAccount registry-token)"
  if [[ "$sa" == *"iam.gke.io/gcp-service-account: \"$gsa\""* ]]; then ok "$f: ServiceAccount registry-token bound to $gsa"
  else bad "$f: ServiceAccount registry-token is not annotated with $gsa"; fi
  role="$(obj "$f" Role registry-token | awk '/^rules:/ {f=1; next} f')"
  want_role='  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["create"]
  - apiGroups: [""]
    resources: ["secrets"]
    resourceNames: ["registry-token"]
    verbs: ["get", "update", "patch"]'
  if [[ "$role" == "$want_role" ]]; then ok "$f: the Role creates Secrets and gets, updates and patches registry-token alone"
  else bad "$f: the Role registry-token is not exactly create, and get/update/patch on registry-token: $role"; fi
  cron="$(obj "$f" CronJob registry-token)"
  first="$(obj "$f" Job registry-token-first)"
  for job in cron first; do
    body="${!job}"
    if grep -qxE ' +serviceAccountName: registry-token' <<<"$body"; then
      ok "$f: the $job Job runs as registry-token"
    else bad "$f: the $job Job does not run as registry-token"; fi
    if grep -qE 'image: "docker\.io/alpine/k8s:[0-9.]+@sha256:[0-9a-f]{64}"$' <<<"$body"; then ok "$f: the $job Job's image is pinned by digest"
    else bad "$f: the $job Job's image is not pinned by digest"; fi
    # It creates or replaces the Secret, never applies it (the token would stay
    # in an annotation), and prints only names.
    # shellcheck disable=SC2016 # $tok is the script's own word, matched literally
    if grep -q 'kubectl replace -f /work/secret.json' <<<"$body" && grep -q 'kubectl create -f /work/secret.json' <<<"$body" \
       && ! grep -q 'kubectl apply' <<<"$body" && ! grep -qE 'echo .*(\$tok|token\.json|secret\.json)' <<<"$body"; then
      ok "$f: the $job Job creates or replaces the Secret, never applies it, and prints no token"
    else bad "$f: the $job Job applies the Secret or prints the token"; fi
  done
  if grep -qxF '  schedule: "*/30 * * * *"' <<<"$cron" && grep -qxF '  concurrencyPolicy: Forbid' <<<"$cron"; then
    ok "$f: the CronJob writes a new token every 30 minutes, one at a time"
  else bad "$f: the CronJob's schedule is not every 30 minutes"; fi
  if grep -qxF '    helm.sh/hook: post-install,post-upgrade' <<<"$first"; then ok "$f: the first token at the install and every upgrade (a hook)"
  else bad "$f: the first token is not a post-install,post-upgrade hook"; fi
done
check defaults.yaml "no registry token by default" '^  name: registry-token' 0
check defaults.env "no registry token or Substrate registry handed by default" '^INFRARED_(REGISTRY_TOKEN|SUBSTRATE_REGISTRY)=' 0
has defaults.env "the chart's repository handed to the operator, Artifact Registry by default" \
  'INFRARED_CHART_REPO="us-central1-docker.pkg.dev/darkshift-preprod/infrared/charts"'

# A control plane on AWS (ADR 0033): every image and the chart from darkshift's
# ECR, ECR's token as the install's pull secret, and the registry handed on so
# Argo CD keeps it after adoption.
ecr=977456087177.dkr.ecr.us-east-1.amazonaws.com
check aws.yaml "aws: every component image from ECR, pinned by digest" \
  'image: 977456087177\.dkr\.ecr\.us-east-1\.amazonaws\.com/infrared-(operator|api|ui|mcp):v0\.1\.0-alpha\.[0-9]+@sha256:[0-9a-f]{64}$' 4
check aws.yaml "aws: nothing from Artifact Registry" 'us-central1-docker\.pkg\.dev' 0
for f in aws aws-irsa aws-adopted; do
  has "$f.env" "$f: the chart from ECR" "INFRARED_CHART_REPO=\"$ecr/charts\""
  has "$f.env" "$f: Substrate's images from ECR" "INFRARED_SUBSTRATE_REGISTRY=\"$ecr/substrate\""
  has "$f.env" "$f: ECR handed to the operator, so adoption keeps it" "INFRARED_IMAGE_REGISTRY=\"$ecr\""
  has "$f.env" "$f: registry-token is the pull secret handed to the operator" 'INFRARED_IMAGE_PULL_SECRET="registry-token"'
  # shellcheck disable=SC2016 # $AWS_REGION is the Job's own word, matched literally
  check "$f.yaml" "$f: the token Job asks ECR, as AWS" 'aws ecr get-login-password --region "\$AWS_REGION"' 2
  check "$f.yaml" "$f: the Secret's user is AWS" 'username: "AWS"' 2
  check "$f.yaml" "$f: no Google metadata server" 'metadata\.google\.internal' 0
done
has aws.env "aws: the token as JSON, the node's role on the node's network" "INFRARED_REGISTRY_TOKEN=\"{\\\"aws\\\":{\\\"hostNetwork\\\":true,\\\"region\\\":\\\"us-east-1\\\"},\\\"registry\\\":\\\"$ecr\\\"}\""
has aws-irsa.env "aws-irsa: the token as JSON, with the IRSA role" \
  "INFRARED_REGISTRY_TOKEN=\"{\\\"aws\\\":{\\\"region\\\":\\\"us-east-1\\\",\\\"roleArn\\\":\\\"arn:aws:iam::977456087177:role/ci-registry-reader\\\"},\\\"registry\\\":\\\"$ecr\\\"}\""
check aws.yaml "aws: hostNetwork for the node's role, on the CronJob and the first Job" '^ +hostNetwork: true$' 2
check aws.yaml "aws: no IRSA annotation without roleArn" 'eks\.amazonaws\.com/role-arn' 0
check aws-irsa.yaml "aws-irsa: the ServiceAccount annotated with the role" \
  '^    eks\.amazonaws\.com/role-arn: "arn:aws:iam::977456087177:role/ci-registry-reader"$' 1
check aws-irsa.yaml "aws-irsa: not on the host's network" 'hostNetwork' 0
check aws-adopted.yaml "aws-adopted: adoption renders no Secrets" '^kind: Secret$' 0

# The generated operator rules must be present (hack/sync-operator.sh ran).
if awk '/BEGIN GENERATED RULES/{f=1;next} /END GENERATED RULES/{f=0} f' \
     "$chart/templates/operator/clusterrole.yaml" | grep -q '^- apiGroups'; then
  ok "operator ClusterRole carries generated rules"
else bad "operator ClusterRole has no generated rules (run hack/sync-operator.sh)"; fi
check defaults.yaml "the operator writes each org's builder ServiceAccount" '^  - serviceaccounts$' 1
# On a Gateway edge the API reads each zone's HTTPRoute for its links
# (workspace TODO item 89): get, nothing more.
route_rule="$(obj defaults ClusterRole infrared-api | awk '/^  - apiGroups: \["gateway\.networking\.k8s\.io"\]$/ {f=1; print; next} f && /^  (- apiGroups:|#)/ {f=0} f')"
if [[ "$route_rule" == *'resources: ["httproutes"]'* && "$route_rule" == *'verbs: ["get"]'* && "$(grep -c . <<<"$route_rule")" == 3 ]]; then
  ok "the API may get HTTPRoutes"
else bad "the API's ClusterRole has no rule to get HTTPRoutes"; fi
# The platform by layer (workspace TODO item 91): the API reads Argo CD's
# controller, the stores' Postgres and its Backups, and the bucket copy's
# CronJob. get and list, nothing more.
api_rules="$(obj defaults ClusterRole infrared-api)"
for rule in 'apps|"statefulsets"' 'batch|"cronjobs"' 'postgresql.cnpg.io|"clusters", "backups"'; do
  group="${rule%%|*}" resources="${rule#*|}"
  # The rule's three lines: its group, its resources, get and list.
  if grep -A2 -xF "  - apiGroups: [\"$group\"]" <<<"$api_rules" | grep -A1 -xF "    resources: [$resources]" |
       grep -qxF '    verbs: ["get", "list"]'; then
    ok "the API may get and list ${resources//\"/} ($group), for the platform by layer"
  else bad "the API's ClusterRole has no rule to get and list ${resources//\"/} ($group)"; fi
done
# Storage policies (infrared-docs-internal ADR 0087 D9): each write records a
# core Event in default. create alone: the API never patches or deletes one.
if grep -A2 -xF '  - apiGroups: [""]' <<<"$api_rules" | grep -A1 -xF '    resources: ["events"]' |
     grep -qxF '    verbs: ["create"]' \
  && [[ "$(yq -r 'select(.kind == "ClusterRole" and .metadata.name == "infrared-api") | [.rules[] | select(.resources[] == "events") | .verbs[]] | sort | join(",")' "$out/defaults.yaml" | { grep -v '^$' || true; })" == "create,get,list" ]]; then
  ok "the API may create Events, which each storage policy write records, and get and list them, nothing more"
else bad "the API's ClusterRole cannot create Events, or may do more with them than create, get and list"; fi

step "cloud identity (ADR 0033: CloudAccount)"
# The install's identity for cloud accounts: the ServiceAccount infrared-cloud,
# always rendered, annotated for the mode set, and INFRARED_CLOUD_IDENTITY on the
# operator and the API in the exact JSON the operator parses
# (infrared-operator internal/controller/cloud_identity.go).
ci_gsa=infrared-cloud@darkshift-preprod.iam.gserviceaccount.com
ci_role=arn:aws:iam::977456087177:role/ci-infrared-cloud
helm template infrared "$chart" -n infrared --set cloudIdentity.gcpServiceAccount=$ci_gsa >"$out/cloud-gcp.yaml"
helm template infrared "$chart" -n infrared --set cloudIdentity.aws.roleARN=$ci_role >"$out/cloud-irsa.yaml"
helm template infrared "$chart" -n infrared --set cloudIdentity.aws.hostNetwork=true >"$out/cloud-ec2.yaml"
helm template infrared "$chart" -n infrared --set cloudIdentity.gcpServiceAccount=$ci_gsa --set cloudIdentity.aws.webIdentity=true >"$out/cloud-web.yaml"
check defaults.yaml "the ServiceAccount infrared-cloud is always made" '^  name: infrared-cloud$' 1
check defaults.yaml "infrared-cloud's token is not mounted" '^automountServiceAccountToken: false$' 1
check defaults.yaml "no cloud identity: no INFRARED_CLOUD_IDENTITY" 'name: INFRARED_CLOUD_IDENTITY$' 0
check defaults.yaml "no cloud identity: infrared-cloud unannotated" '(iam\.gke\.io/gcp-service-account|eks\.amazonaws\.com/role-arn): ' 0
check cloud-gcp.yaml "Google: infrared-cloud bound by Workload Identity" "^    iam\.gke\.io/gcp-service-account: \"$ci_gsa\"$" 1
check cloud-gcp.yaml "Google: the operator and the API get the service account" "value: \"\{\\\\\"gcpServiceAccount\\\\\":\\\\\"$ci_gsa\\\\\"\}\"$" 2
check cloud-irsa.yaml "IRSA: infrared-cloud annotated with the role" "^    eks\.amazonaws\.com/role-arn: \"$ci_role\"$" 1
check cloud-irsa.yaml "IRSA: the role in the JSON" "value: \"\{\\\\\"aws\\\\\":\{\\\\\"roleARN\\\\\":\\\\\"$ci_role\\\\\"\}\}\"$" 2
check cloud-ec2.yaml "EC2: hostNetwork in the JSON, no annotation" 'value: "\{\\"aws\\":\{\\"hostNetwork\\":true\}\}"$' 2
check cloud-ec2.yaml "EC2: infrared-cloud unannotated" '(iam\.gke\.io/gcp-service-account|eks\.amazonaws\.com/role-arn): ' 0
check cloud-web.yaml "both clouds: web identity beside the service account" "value: \"\{\\\\\"aws\\\\\":\{\\\\\"webIdentity\\\\\":true\},\\\\\"gcpServiceAccount\\\\\":\\\\\"$ci_gsa\\\\\"\}\"$" 2
refuse "two AWS modes fail" "set at most one of roleARN, hostNetwork and webIdentity" \
  --set cloudIdentity.aws.hostNetwork=true --set cloudIdentity.aws.webIdentity=true
refuse "a cloud identity that is not a Google service account fails" "at '/cloudIdentity/gcpServiceAccount'" \
  --set cloudIdentity.gcpServiceAccount=someone@example.com
refuse "a role that is not an IAM role ARN fails" "at '/cloudIdentity/aws/roleARN'" \
  --set cloudIdentity.aws.roleARN=arn:aws:s3:::bucket
# The CloudAccount CRD and the operator's rights to it (hack/sync-operator.sh).
check defaults.yaml "the CloudAccount CRD is included" '^    kind: CloudAccount$' 1
cr="$(awk '/^kind: ClusterRole$/{c=1} c' "$out/defaults.yaml")"
if grep -qxF '  - cloudaccounts/status' <<<"$cr" && grep -qxF '  - cloudaccounts' <<<"$cr"; then ok "the operator may read CloudAccounts and write their status"
else bad "the operator's ClusterRole lacks cloudaccounts or cloudaccounts/status (run hack/sync-operator.sh)"; fi

step "org registries' credentials (ADR 0033: Registry)"
# The namespace the credential Jobs write tokens to, where infrared-cloud may
# create and update Secrets and nothing else; the operator learns its name.
helm template infrared "$chart" -n infrared --set registryCredentials.namespace=ci-registry-creds >"$out/registry-creds.yaml"
check defaults.yaml "the credentials namespace is made" '^  name: infrared-registry-credentials$' 1
check defaults.yaml "infrared-cloud may create and update Secrets there, nothing more" '^    verbs: \["create", "update"\]$' 1
subj="$(yq 'select(.kind == "RoleBinding" and .metadata.name == "infrared-cloud-registry-credentials") | .subjects[0] | .kind + " " + .namespace + "/" + .name' "$out/defaults.yaml")"
if [[ "$subj" == "ServiceAccount infrared/infrared-cloud" ]]; then ok "the RoleBinding's subject is infrared/infrared-cloud"
else bad "the credentials RoleBinding binds '$subj', not ServiceAccount infrared/infrared-cloud"; fi
check defaults.yaml "the operator learns the credentials namespace" 'name: INFRARED_REGISTRY_CREDENTIALS_NAMESPACE$' 1
check registry-creds.yaml "another namespace: made and handed to the operator" '^  name: ci-registry-creds$|value: "ci-registry-creds"$' 2
refuse "a credentials namespace that is not a DNS label fails" "at '/registryCredentials/namespace'" \
  --set registryCredentials.namespace=Not_A_Name
step "OpenTofu's state namespace (workload Clusters)"
# infrared-tofu reads and writes Secrets and Leases in the state namespace alone:
# no Role of it in Infrared's own namespace, so it reaches none of its Secrets.
helm template infrared "$chart" -n infrared --set tofuState.namespace=ci-tofu-state >"$out/tofu-state.yaml"
check defaults.yaml "the state namespace is made" '^  name: infrared-tofu-state$' 1
tofu_ns="$(yq 'select(.kind == "Role" and .metadata.name == "infrared-tofu") | .metadata.namespace' "$out/defaults.yaml")"
if [[ "$tofu_ns" == "infrared-tofu-state" ]]; then ok "infrared-tofu's Role is in the state namespace alone"
else bad "infrared-tofu's Role is in '$tofu_ns', not infrared-tofu-state"; fi
# A build writes the new cluster's kubeconfig there with the kubernetes provider, which patches (ADR 0047).
verbs="$(yq 'select(.kind == "Role" and .metadata.name == "infrared-tofu") | .rules[] | select(.resources[0] == "secrets") | .verbs | join(",")' "$out/defaults.yaml")"
if [[ "$verbs" == "get,list,create,update,patch,delete" ]]; then ok "infrared-tofu may write the built cluster's kubeconfig Secret beside its state"
else bad "infrared-tofu's Secret verbs are '$verbs'"; fi
subj="$(yq 'select(.kind == "RoleBinding" and .metadata.name == "infrared-tofu") | .subjects[0] | .kind + " " + .namespace + "/" + .name' "$out/defaults.yaml")"
if [[ "$subj" == "ServiceAccount infrared/infrared-tofu" ]]; then ok "the state RoleBinding's subject is infrared/infrared-tofu"
else bad "the state RoleBinding binds '$subj', not ServiceAccount infrared/infrared-tofu"; fi
check defaults.yaml "the operator learns the state namespace" 'name: INFRARED_TOFU_STATE_NAMESPACE$' 1
check tofu-state.yaml "another state namespace: made and handed to the operator" '^  name: ci-tofu-state$|value: "ci-tofu-state"$' 2
refuse "a state namespace that is not a DNS label fails" "at '/tofuState/namespace'" --set tofuState.namespace=Not_A_Name
# The Registry CRD, the Organization's buildRegistry and the operator's rights to Registries.
check defaults.yaml "the Registry CRD is included" '^    kind: Registry$' 1
check defaults.yaml "the Organization CRD has buildRegistry" '^              buildRegistry:$' 1
cr="$(awk '/^kind: ClusterRole$/{c=1} c' "$out/defaults.yaml")"
if grep -qxF '  - registries' <<<"$cr" && grep -qxF '  - registries/status' <<<"$cr" && grep -qxF '  - registries/finalizers' <<<"$cr"; then ok "the operator may manage Registries, their status and finalizers"
else bad "the operator's ClusterRole lacks registries, registries/status or registries/finalizers (run hack/sync-operator.sh)"; fi

# Sign-in: the platform admin's password is on unless the values turn it off
# (the API keeps it on until Sign in with Google has worked), and Google's
# OAuth client goes into infrared-platform-tokens, ID and secret together,
# trimmed, which the API reads at use; after adoption the Secret is the
# install's and nothing renders it.
printf '  GOCSPX-ci-google-secret\n\n' >"$out/ci-google-secret"
google_secret=(--set-file "platformTokens.googleClientSecret=$out/ci-google-secret")
helm template infrared "$chart" -n infrared -f "$chart/ci/sign-in-values.yaml" "${google_secret[@]}" >"$out/sign-in.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" -f "$chart/ci/sign-in-values.yaml" "${google_secret[@]}" >"$out/sign-in-install.yaml"
helm template infrared "$chart" -n infrared "${adopted[@]}" -f "$chart/ci/sign-in-values.yaml" "${google_secret[@]}" \
  --set platformTokens.existingSecret=infrared-platform-tokens >"$out/sign-in-adopted.yaml"
if helm lint --strict "$chart" "${install[@]}" -f "$chart/ci/sign-in-values.yaml" "${google_secret[@]}" >"$out/lint.log" 2>&1; then
  ok "lint install with Sign in with Google and password sign-in asked off"
else cat "$out/lint.log"; bad "lint install with Sign in with Google"; fi
envs sign-in
has defaults.env "password sign-in on by default" 'INFRARED_SIGN_IN_PASSWORD="true"'
has sign-in.env "signIn.password.enabled false reaches the API" 'INFRARED_SIGN_IN_PASSWORD="false"'
check defaults.yaml "no Google client by default" '^  google-client-' 0
if [[ "$(keys sign-in)" == "google-client-id google-client-secret" &&
      "$(secret sign-in infrared-platform-tokens google-client-id)" == 123456789012-abcdefghijklmnopqrstuvwxyz012345.apps.googleusercontent.com &&
      "$(secret sign-in infrared-platform-tokens google-client-secret)" == GOCSPX-ci-google-secret ]]; then
  ok "the Google client alone renders infrared-platform-tokens: google-client-id and google-client-secret, trimmed"
else bad "infrared-platform-tokens does not hold the Google client as given, trimmed"; fi
if [[ "$(keys sign-in-install)" == "cloudflare-api-token backup-access-key-id backup-secret-access-key google-client-id google-client-secret" ]]; then
  ok "install: the Google client beside the other tokens"
else bad "install: infrared-platform-tokens' keys are '$(keys sign-in-install)'"; fi
check sign-in-adopted.yaml "after adoption the Google client renders no Secret" '^kind: Secret$' 0
check defaults.yaml "the Installation CRD has spec.signIn.google.allowedDomains" '^                      allowedDomains:$' 1
refuse "a Google client ID without its secret fails" "platformTokens.googleClientId and platformTokens.googleClientSecret go together" \
  -f "$chart/ci/sign-in-values.yaml"
refuse "a Google client secret without its ID fails" "platformTokens.googleClientId and platformTokens.googleClientSecret go together" \
  "${google_secret[@]}"
refuse "a Google client secret in the client ID's place fails" "at '/platformTokens/googleClientId'" \
  --set platformTokens.googleClientId=GOCSPX-not-an-id "${google_secret[@]}"
refuse "signIn.password.enabled as a string fails" "at '/signIn/password/enabled'" --set-string signIn.password.enabled=false

step "identity (ADR 0042): break glass, Workspace groups, git connectors"
# The kinds the API writes and the operator's GitHub team sync reads, synced
# from infrared-operator api/v0.55.0: BreakGlass, the root user's record (a
# bcrypt hash, never a Secret), a person's User and a forge's GitConnector;
# teams' Workspace group and GitHub team; the Installation's switch that ends
# ADR 0039's D5, and its admin with no Secret.
check defaults.yaml "the BreakGlass, User and GitConnector CRDs are included" '^    kind: (BreakGlass|User|GitConnector)$' 3
# accessGroups (ADR 0049) beside the deprecated teams, for one release: each has both.
check defaults.yaml "the Organization CRD has accessGroups' and teams' googleGroup and githubTeam, and their statuses' githubTeam" \
  '^                    (googleGroup|githubTeam):$' 6
check defaults.yaml "the Installation CRD has spec.signIn.google.groupRoles" '^                      groupRoles:$' 1
# ADR 0046 phase 3: a zone's guard may roll back, and a Release's zone may be RollingBack or RolledBack.
if [[ "$(yq -o=json -I=0 '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.delivery.properties.zones.items.properties.guard.properties.rollback.enum' \
      "$chart/crds/infrared.darkshift.io_products.yaml")" == '["notify","rollback"]' ]]; then
  ok "the Product CRD's guard.rollback takes notify and rollback"
else
  bad "the Product CRD's guard.rollback takes notify and rollback"
fi
if yq -o=json -I=0 '.spec.versions[0].schema.openAPIV3Schema.properties.status.properties.zones.items.properties.phase.enum' \
    "$chart/crds/infrared.darkshift.io_releases.yaml" | grep -q '"RolledBack"'; then
  ok "the Release CRD's zone phase takes RollingBack and RolledBack"
else
  bad "the Release CRD's zone phase takes RollingBack and RolledBack"
fi
# ADR 0046 phase 4: a Product delivers isolated or umbrella, and a zone's pin names the umbrella chart's tag.
if [[ "$(yq -o=json -I=0 '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.delivery.properties.strategy.enum' \
      "$chart/crds/infrared.darkshift.io_products.yaml")" == '["isolated","umbrella"]' ]]; then
  ok "the Product CRD's delivery.strategy takes isolated and umbrella"
else
  bad "the Product CRD's delivery.strategy takes isolated and umbrella (run hack/sync-operator.sh)"
fi
if [[ "$(yq '.spec.versions[0].schema.openAPIV3Schema.properties.status.properties.zones.items.properties.previous.properties.chart.type' \
      "$chart/crds/infrared.darkshift.io_releases.yaml")" == "string" ]]; then
  ok "the Release CRD's zone pins name the umbrella chart's tag"
else
  bad "the Release CRD's zone pins name the umbrella chart's tag (run hack/sync-operator.sh)"
fi
# ADR 0046 phase 5: a zone may target the control plane, and the delivery carries the charts it publishes.
if [[ "$(yq -o=json -I=0 '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.delivery.properties.zones.items.properties.target.enum' \
      "$chart/crds/infrared.darkshift.io_products.yaml")" == '["controlPlane","external"]' ]] &&
   [[ "$(yq '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.delivery.properties.charts.properties.chartRegistry.type' \
      "$chart/crds/infrared.darkshift.io_products.yaml")" == "string" ]]; then
  ok "the Product CRD's zones may target the control plane or an external install (ADR 0067 D6), with the delivery's charts"
else
  bad "the Product CRD's zones may target the control plane or an external install (ADR 0067 D6), with the delivery's charts (run hack/sync-operator.sh)"
fi
if [[ "$(yq -o=json -I=0 '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.admin.required' \
      "$chart/crds/infrared.darkshift.io_installations.yaml")" == '["email"]' ]]; then
  ok "the Installation's admin needs its email alone: passwordSecretRef is optional"
else bad "the Installation CRD still requires spec.admin.passwordSecretRef (run hack/sync-operator.sh)"; fi
# operator_can <resource> <verb>...: the operator's ClusterRole grants each verb
# on that Infrared resource.
operator_can() {
  local res="$1" verbs v; shift
  verbs="$(yq "select(.kind == \"ClusterRole\" and .metadata.name == \"infrared-operator\") | .rules[]
    | select(.apiGroups[] == \"infrared.darkshift.io\") | select(.resources[] == \"$res\") | .verbs[]" "$out/defaults.yaml")"
  for v in "$@"; do grep -qxF -- "$v" <<<"$verbs" || return 1; done
}
if operator_can users get list watch && operator_can gitconnectors get list watch &&
   operator_can organizations/status get update patch; then
  ok "the operator may read Users and GitConnectors and write Organizations' status, for the GitHub team sync"
else bad "the operator's ClusterRole cannot read users or gitconnectors, or write organizations/status (run hack/sync-operator.sh)"; fi
# Included agent runs are counted per person, on the owner's User (workspace TODO 806).
if operator_can users/status get update patch; then
  ok "the operator may write Users' status, where a person's included runs are counted"
else bad "the operator's ClusterRole cannot write users/status (run hack/sync-operator.sh)"; fi
# The API writes the new kinds and their status, and the Secret
# infrared-git-connectors, with the rules it had: every Infrared kind, and
# Secrets with no delete. The backup reads every Infrared kind.
id_api="$(obj defaults ClusterRole infrared-api)"
if grep -A1 -xF '  - apiGroups: ["infrared.darkshift.io"]' <<<"$id_api" | grep -qxF '    resources: ["*", "*/status"]' &&
   grep -A1 -xF '    resources: ["secrets"]' <<<"$id_api" | grep -qxF '    verbs: ["get", "list", "create", "update", "patch"]'; then
  ok "the API may write every Infrared kind and its status, and Secrets, which it never deletes"
else bad "the API's ClusterRole no longer covers every Infrared kind, or may delete Secrets"; fi
if grep -A1 -xF '  - apiGroups: ["infrared.darkshift.io"]' <<<"$(obj defaults ClusterRole infrared-backup)" |
     grep -qxF '    resources: ["*"]'; then
  ok "the backup reads every Infrared kind: BreakGlass, User and GitConnector among them"
else bad "the backup's ClusterRole no longer reads every Infrared kind"; fi
# No Secret holds anything of the root user: no template or value names the
# old infrared-admin.
if grep -rlF 'infrared-admin' "$chart/templates" "$chart/values.yaml" "$chart/values.schema.json" >"$out/infrared-admin.log"; then
  cat "$out/infrared-admin.log"; bad "the chart names the Secret infrared-admin"
else ok "no template or value names the Secret infrared-admin"; fi
# A fake directory and plain-http connectors are for tests and a local stack
# (api.extraEnv), never the chart's.
if grep -rlE 'INFRARED_(DIRECTORY_BASE_URL|ALLOW_HTTP_CONNECTORS)' "$chart/templates" >"$out/test-only-env.log"; then
  cat "$out/test-only-env.log"; bad "a template sets INFRARED_DIRECTORY_BASE_URL or INFRARED_ALLOW_HTTP_CONNECTORS"
else ok "no template sets the API's test-only INFRARED_DIRECTORY_BASE_URL or INFRARED_ALLOW_HTTP_CONNECTORS"; fi
# The API's settings, each rendered only when set: by default the directory's
# API, interval and max age, the API's own defaults; set, each reaches the API
# alone; emptied, none. The API impersonates the directory's account itself, so
# its ServiceAccount carries no annotation.
ci_directory=infrared-directory@example-project.iam.gserviceaccount.com
identity=(--set "api.directory.serviceAccount=$ci_directory,api.directory.api=cloud-identity"
  --set "api.directory.interval=90s,api.directory.maxAge=5m,api.clientAddressHeader=CF-Connecting-IP"
  --set gitea.browserURL=https://git.example.com)
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" "${identity[@]}" >"$out/identity.yaml"
helm template infrared "$chart" -n infrared --set api.directory.api=,api.directory.interval=,api.directory.maxAge= \
  >"$out/identity-empty.yaml"
if helm lint --strict "$chart" "${install[@]}" "${gitea[@]}" "${identity[@]}" >"$out/lint.log" 2>&1; then
  ok "lint install with the directory, the client address header and Gitea's browser address"
else cat "$out/lint.log"; bad "lint install with the directory, the client address header and Gitea's browser address"; fi
envs identity; envs identity-empty
has defaults.env "by default the directory reads through the Admin SDK" 'INFRARED_DIRECTORY_API="admin"'
has defaults.env "...every two minutes" 'INFRARED_DIRECTORY_INTERVAL="2m"'
has defaults.env "...and a read gives roles for ten" 'INFRARED_DIRECTORY_MAX_AGE="10m"'
check defaults.env "no directory account, client address header or Gitea browser address by default" \
  '^INFRARED_(DIRECTORY_SERVICE_ACCOUNT|CLIENT_ADDRESS_HEADER|GITEA_BROWSER_URL)=' 0
has identity.env "the directory's account reaches the API" "INFRARED_DIRECTORY_SERVICE_ACCOUNT=\"$ci_directory\""
has identity.env "...its API" 'INFRARED_DIRECTORY_API="cloud-identity"'
has identity.env "...its interval" 'INFRARED_DIRECTORY_INTERVAL="90s"'
has identity.env "...and its max age" 'INFRARED_DIRECTORY_MAX_AGE="5m"'
has identity.env "the client address header reaches the API" 'INFRARED_CLIENT_ADDRESS_HEADER="CF-Connecting-IP"'
has identity.env "Gitea's browser address reaches the API" 'INFRARED_GITEA_BROWSER_URL="https://git.example.com"'
id_env='^            - name: INFRARED_(DIRECTORY_(SERVICE_ACCOUNT|API|INTERVAL|MAX_AGE)|CLIENT_ADDRESS_HEADER|GITEA_BROWSER_URL)$'
if [[ "$(objn identity Deployment infrared-api "$id_env")" == 6 && "$(grep -cE -- "$id_env" "$out/identity.yaml")" == 6 ]]; then
  ok "the six reach the API alone"
else bad "the directory's settings, the client address header or Gitea's browser address reach another container, or not the API"; fi
check identity-empty.env "emptied, the directory's API, interval and max age are left to the API" '^INFRARED_DIRECTORY_' 0
if [[ "$(objn identity ServiceAccount infrared-api 'iam\.gke\.io/gcp-service-account')" == 0 ]]; then
  ok "the API's ServiceAccount carries no Workload Identity annotation for the directory"
else bad "the API's ServiceAccount is annotated with a Google service account"; fi
refuse "Gitea's browser address without gitea.enabled fails" \
  "gitea.browserURL is the address browsers open the Gitea this chart runs at: it needs gitea.enabled" \
  --set gitea.browserURL=https://git.example.com
refuse "Gitea's browser address over plain http, other than localhost, fails" "at '/gitea/browserURL'" \
  "${gitea[@]}" --set gitea.browserURL=http://git.example.com
refuse "a directory account that is not a Google service account fails" "at '/api/directory/serviceAccount'" \
  --set api.directory.serviceAccount=someone@example.com
refuse "a directory API other than admin or cloud-identity fails" "at '/api/directory/api'" --set api.directory.api=ldap
refuse "a directory interval that is not a Go duration fails" "at '/api/directory/interval'" \
  --set api.directory.interval=two-minutes
refuse "a client address header that is not a header name fails" "at '/api/clientAddressHeader'" \
  --set-string 'api.clientAddressHeader=CF Connecting IP'
refuse "a callers' address over plain http fails" "at '/api/callersURL'" --set api.callersURL=http://hooks.example.com
refuse "a callers' address with a path fails" "at '/api/callersURL'" --set api.callersURL=https://hooks.example.com/api
refuse "a public write address with a path fails" "at '/telemetry/publicURL'" \
  --set telemetry.publicURL=https://telemetry.example.com/api
# The extension slot's Google identity (api.slotGoogleGroups; ADR 0042's A13 and ADR 0020): the API's rollout
# flag slotGoogleIdentity is infrared-api's, set in api.flags like any flag, so it needs no value here; the groups
# whose people it passes reach the API alone, comma-joined, only when listed, at most five, each an address.
helm template infrared "$chart" -n infrared --set 'api.slotGoogleGroups={infrared-darkshift-sales@darkshift.io}' \
  --set api.flags.slotGoogleIdentity=true >"$out/slot-groups.yaml"
helm template infrared "$chart" -n infrared --set 'api.slotGoogleGroups={sales@example.com,ops-sales@example.com}' >"$out/slot-groups-two.yaml"
helm template infrared "$chart" -n infrared --set-json 'api.slotGoogleGroups=[]' >"$out/slot-groups-empty.yaml"
if helm lint --strict "$chart" --set 'api.slotGoogleGroups={sales@example.com}' >"$out/lint.log" 2>&1; then ok "lint with a group listed for the extension slot"
else cat "$out/lint.log"; bad "lint with a group listed for the extension slot"; fi
envs slot-groups; envs slot-groups-two; envs slot-groups-empty
check defaults.env "no group is listed for the extension slot by default" '^INFRARED_SLOT_GOOGLE_GROUPS=' 0
check slot-groups-empty.env "emptied, none is listed" '^INFRARED_SLOT_GOOGLE_GROUPS=' 0
has slot-groups.env "a listed group reaches the API" 'INFRARED_SLOT_GOOGLE_GROUPS="infrared-darkshift-sales@darkshift.io"'
has slot-groups-two.env "a list is comma-joined, in order" 'INFRARED_SLOT_GOOGLE_GROUPS="sales@example.com,ops-sales@example.com"'
slot_env='^            - name: INFRARED_SLOT_GOOGLE_GROUPS$'
if [[ "$(objn slot-groups Deployment infrared-api "$slot_env")" == 1 && "$(grep -cE -- "$slot_env" "$out/slot-groups.yaml")" == 1 ]]; then
  ok "the groups reach the API alone"
else bad "the extension slot's groups reach another container, or not the API"; fi
check slot-groups.yaml "the rollout flag is a flag like any: api.flags renders it, as a string, with no value of its own" '^  slotGoogleIdentity: "true"$' 1
check defaults.yaml "the flag is off by default: no ConfigMap key" 'slotGoogleIdentity' 0
# The generated Secrets are given fixed values, so the two renders can be compared.
slot_fixed=(--set "setup.token=ci-setup,session.key=ci-session,mcp.token=ci-mcp,mcp.access.token=ci-mcp-access")
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" >"$out/slot-groups-plain.yaml"
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" --set 'api.slotGoogleGroups={sales@example.com,ops-sales@example.com}' >"$out/slot-groups-fixed.yaml"
slot_diff="$(diff "$out/slot-groups-plain.yaml" "$out/slot-groups-fixed.yaml" || true)"
if [[ "$(grep -c '^<' <<<"$slot_diff" || true)" == 0 && "$(grep -E '^>' <<<"$slot_diff" | grep -vcE '^> +#' || true)" == 2 ]]; then
  ok "listing groups adds the API's one variable, with its comment, and changes nothing else"
else bad "listing groups for the extension slot changed more than the API's environment"; fi
refuse "a slot group that is no address fails" "at '/api/slotGoogleGroups/0'" --set 'api.slotGoogleGroups={sales}'
refuse "a slot group in capitals fails" "at '/api/slotGoogleGroups/0'" --set 'api.slotGoogleGroups={Sales@Example.com}'
refuse "a slot group with a comma in it fails, since the list is comma-joined" "at '/api/slotGoogleGroups/0'" \
  --set 'api.slotGoogleGroups={a@example.com\,b@example.com}'
refuse "six slot groups fail" "at '/api/slotGoogleGroups'" --set 'api.slotGoogleGroups={a@b.io,b@b.io,c@b.io,d@b.io,e@b.io,f@b.io}'
refuse "a slot group listed twice fails" "at '/api/slotGoogleGroups'" --set 'api.slotGoogleGroups={a@b.io,a@b.io}'
# Agents' access (api.agentGroups; workspace TODO 1200): the API's rollout flag agentAccess is infrared-api's, set in
# api.flags like any flag, so it needs no value here; the groups whose people are agents reach the API alone,
# comma-joined, only when listed, at most five, each an address.
# The groups need the directory that reads them (api.directory.serviceAccount): the chart refuses them without it.
agent_dir=(--set api.directory.serviceAccount=infrared-directory@example-project.iam.gserviceaccount.com)
helm template infrared "$chart" -n infrared "${agent_dir[@]}" --set 'api.agentGroups={agents@example.com}' \
  --set api.flags.agentAccess=true >"$out/agent-groups.yaml"
helm template infrared "$chart" -n infrared "${agent_dir[@]}" --set 'api.agentGroups={agents@example.com,bots@example.com}' \
  >"$out/agent-groups-two.yaml"
helm template infrared "$chart" -n infrared --set-json 'api.agentGroups=[]' >"$out/agent-groups-empty.yaml"
if helm lint --strict "$chart" "${agent_dir[@]}" --set 'api.agentGroups={agents@example.com}' >"$out/lint.log" 2>&1; then
  ok "lint with an agents' group listed"
else cat "$out/lint.log"; bad "lint with an agents' group listed"; fi
envs agent-groups; envs agent-groups-two; envs agent-groups-empty
check defaults.env "no agents' group is listed by default" '^INFRARED_AGENT_GROUPS=' 0
check agent-groups-empty.env "emptied, no agents' group is listed" '^INFRARED_AGENT_GROUPS=' 0
has agent-groups.env "a listed agents' group reaches the API" 'INFRARED_AGENT_GROUPS="agents@example.com"'
has agent-groups-two.env "a list of agents' groups is comma-joined, in order" 'INFRARED_AGENT_GROUPS="agents@example.com,bots@example.com"'
agent_env='^            - name: INFRARED_AGENT_GROUPS$'
if [[ "$(objn agent-groups Deployment infrared-api "$agent_env")" == 1 && "$(grep -cE -- "$agent_env" "$out/agent-groups.yaml")" == 1 ]]; then
  ok "the agents' groups reach the API alone"
else bad "the agents' groups reach another container, or not the API"; fi
check agent-groups.yaml "the rollout flag agentAccess is a flag like any: api.flags renders it, as a string, with no value of its own" \
  '^  agentAccess: "true"$' 1
check defaults.yaml "agentAccess is off by default: no ConfigMap key" 'agentAccess' 0
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" "${agent_dir[@]}" >"$out/agent-groups-plain.yaml"
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" "${agent_dir[@]}" \
  --set 'api.agentGroups={agents@example.com,bots@example.com}' >"$out/agent-groups-fixed.yaml"
agent_diff="$(diff "$out/agent-groups-plain.yaml" "$out/agent-groups-fixed.yaml" || true)"
if [[ "$(grep -c '^<' <<<"$agent_diff" || true)" == 0 && "$(grep -E '^>' <<<"$agent_diff" | grep -vcE '^> +#' || true)" == 2 ]]; then
  ok "listing agents' groups adds the API's one variable, with its comment, and changes nothing else"
else bad "listing agents' groups changed more than the API's environment"; fi
refuse "an agents' group that is no address fails" "at '/api/agentGroups/0'" --set 'api.agentGroups={agents}'
refuse "an agents' group in capitals fails" "at '/api/agentGroups/0'" --set 'api.agentGroups={Agents@Example.com}'
refuse "an agents' group with a comma in it fails, since the list is comma-joined" "at '/api/agentGroups/0'" \
  --set 'api.agentGroups={a@example.com\,b@example.com}'
refuse "six agents' groups fail" "at '/api/agentGroups'" --set 'api.agentGroups={a@b.io,b@b.io,c@b.io,d@b.io,e@b.io,f@b.io}'
refuse "an agents' group listed twice fails" "at '/api/agentGroups'" --set 'api.agentGroups={a@b.io,a@b.io}'
# With the directory off no read of the groups could work, and the API refuses to start: the chart refuses first.
refuse "agents' groups with the directory off fail" \
  "api.agentGroups names Workspace groups whose people are agents, and api.directory.serviceAccount is empty" \
  --set 'api.agentGroups={agents@example.com}'
# The router's sign-in (signInGate.hosts; darkshiftio/private-access, a route with signIn): the install's own tools'
# names reach the API alone, comma-joined, only when listed, each a lower-case host name, once. No rollout flag: the
# list is the switch, and empty, as by default, renders nothing.
gate_hosts='signInGate.hosts={docs-internal.infrared-cp-google.private.darkshift.io,chatwoot.infrared-cp-google.private.darkshift.io}'
helm template infrared "$chart" -n infrared --set "$gate_hosts" >"$out/sign-in-gate.yaml"
helm template infrared "$chart" -n infrared --set-json 'signInGate.hosts=[]' >"$out/sign-in-gate-empty.yaml"
if helm lint --strict "$chart" --set "$gate_hosts" >"$out/lint.log" 2>&1; then ok "lint with tools behind the router's sign-in"
else cat "$out/lint.log"; bad "lint with tools behind the router's sign-in"; fi
envs sign-in-gate; envs sign-in-gate-empty
check defaults.env "no tool is behind the router's sign-in by default" '^INFRARED_SIGN_IN_GATE_HOSTS=' 0
check sign-in-gate-empty.env "emptied, none is" '^INFRARED_SIGN_IN_GATE_HOSTS=' 0
has sign-in-gate.env "the listed names reach the API, comma-joined, in order" \
  'INFRARED_SIGN_IN_GATE_HOSTS="docs-internal.infrared-cp-google.private.darkshift.io,chatwoot.infrared-cp-google.private.darkshift.io"'
gate_env='^            - name: INFRARED_SIGN_IN_GATE_HOSTS$'
if [[ "$(objn sign-in-gate Deployment infrared-api "$gate_env")" == 1 && "$(grep -cE -- "$gate_env" "$out/sign-in-gate.yaml")" == 1 ]]; then
  ok "the names reach the API alone"
else bad "the router's sign-in names reach another container, or not the API"; fi
# The generated Secrets are given fixed values, so the renders can be compared.
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" >"$out/sign-in-gate-plain.yaml"
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" --set-json 'signInGate.hosts=[]' >"$out/sign-in-gate-plain-empty.yaml"
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" --set "$gate_hosts" >"$out/sign-in-gate-fixed.yaml"
if cmp -s "$out/sign-in-gate-plain.yaml" "$out/sign-in-gate-plain-empty.yaml"; then ok "an empty list renders what no list does"
else bad "an empty signInGate.hosts changed the render"; fi
gate_diff="$(diff "$out/sign-in-gate-plain.yaml" "$out/sign-in-gate-fixed.yaml" || true)"
if [[ "$(grep -c '^<' <<<"$gate_diff" || true)" == 0 && "$(grep -E '^>' <<<"$gate_diff" | grep -vcE '^> +#' || true)" == 2 ]]; then
  ok "listing tools adds the API's one variable, with its comment, and changes nothing else"
else bad "listing tools behind the router's sign-in changed more than the API's environment"; fi
refuse "a tool's name with a scheme fails" "at '/signInGate/hosts/0'" --set 'signInGate.hosts={https://docs.example.com}'
refuse "a tool's name with a port fails" "at '/signInGate/hosts/0'" --set 'signInGate.hosts={docs.example.com:443}'
refuse "a tool's name with a path fails" "at '/signInGate/hosts/0'" --set 'signInGate.hosts={docs.example.com/guide}'
refuse "a wildcard fails" "at '/signInGate/hosts/0'" --set 'signInGate.hosts={*.example.com}'
refuse "a tool's name in capitals fails" "at '/signInGate/hosts/0'" --set 'signInGate.hosts={Docs.Example.com}'
refuse "an address, not a name, fails" "at '/signInGate/hosts/0'" --set 'signInGate.hosts={10.0.0.1}'
refuse "one label alone fails" "at '/signInGate/hosts/0'" --set 'signInGate.hosts={docs}'
refuse "a tool's name with a comma in it fails, since the list is comma-joined" "at '/signInGate/hosts/0'" \
  --set 'signInGate.hosts={a.example.com\,b.example.com}'
refuse "a tool's name listed twice fails" "at '/signInGate/hosts'" --set 'signInGate.hosts={a.example.com,a.example.com}'
refuse "a key of signInGate the API does not read fails" "at '/signInGate'" --set signInGate.enabled=true
# An extension's roles (ui.extensions[].roles; infrared-docs-internal ADR 0020, its update of 2026-12-11): the
# API's rollout flag extensionRoles is infrared-api's, set in api.flags like any flag, so it needs no value here.
# The role words and the groups that hold them reach the API alone, as one JSON object, only when an entry lists
# a role, and never /extensions.json. An extension with roles asks the check through a location of its own, which
# names it to the API; one without asks as before. Every extension location sends X-Infrared-Roles as the check
# answered it, with roles listed or not, so a browser's own never passes.
# ext_auth <render> <id>: the check each of that extension's locations asks, in order.
ext_auth() {
  yq 'select(.kind == "ConfigMap" and .metadata.name == "infrared-ui-extensions") | .data["server.conf"]' "$out/$1.yaml" |
    awk -v id="$2" '/^location \^~ \/ext\// {in_ext = index($3, "/ext/" id "/") == 1} in_ext && $1 == "auth_request" {gsub(/;/, "", $2); print $2}' |
    tr '\n' ' ' | sed 's/ $//'
}
# ext_named <render> <id>: the body of that extension's own check location, each directive ended with a bar.
ext_named() {
  yq 'select(.kind == "ConfigMap" and .metadata.name == "infrared-ui-extensions") | .data["server.conf"]' "$out/$1.yaml" |
    awk -v open="location = /_ext_auth/$2 {" '$0 == open {p = 1; next} p && /^\}$/ {p = 0} p {sub(/^ +/, ""); printf "%s|", $0}'
}
envs extensions; envs extensions-shared; envs extensions-own
if [[ "$(ext_auth extensions back-office)" == "/_ext_auth/back-office /_ext_auth/back-office" &&
      "$(ext_auth extensions field-notes)" == "/_ext_auth /_ext_auth" ]]; then
  ok "an extension with roles asks the check by its name in each of its locations; the other asks as before"
else bad "the checks asked are back-office's $(ext_auth extensions back-office) and field-notes' $(ext_auth extensions field-notes)"; fi
if [[ "$(ext_named extensions back-office)" == 'internal;|rewrite ^ /_ext_auth?extension=back-office? last;|' ]]; then
  ok "its check is internal and names it to the API, whatever the request's own query"
else bad "back-office's check location is $(ext_named extensions back-office)"; fi
check extensions.yaml "one such location, for the one extension with roles" '^    location = /_ext_auth/' 1
for f in extensions-shared extensions-own; do
  check "$f.yaml" "$f: no entry lists a role, so no check names an extension" '^ +(location = |auth_request |rewrite \^ )/_ext_auth[/?]' 0
  check "$f.env" "$f: ...and no roles reach the API" '^INFRARED_EXTENSION_ROLES=' 0
done
for f in extensions extensions-shared extensions-own; do
  check "$f.yaml" "$f: the roles are read from the auth response in every location" \
    '^      auth_request_set [$]ext_roles [$]upstream_http_x_infrared_roles;$' 4
  check "$f.yaml" "$f: ...and sent on, empty or not, so a browser's own never passes" '^      proxy_set_header X-Infrared-Roles [$]ext_roles;$' 4
  check "$f.yaml" "$f: nothing but the auth response's variable sets X-Infrared-Roles" \
    '^ +(auth_request_set|proxy_set_header) +(X-Infrared-Roles|[$]ext_roles) ' 8
done
check defaults.env "no extension roles by default" '^INFRARED_EXTENSION_ROLES=' 0
has extensions.env "the roles reach the API as one JSON object: each extension's words, each to its groups" \
  'INFRARED_EXTENSION_ROLES="{\"back-office\":{\"admin\":[\"leadership@example.com\"],\"viewer\":[\"staff@example.com\",\"sales@example.com\"]}}"'
if [[ "$(yq -o json -I0 'select(.kind == "Deployment" and .metadata.name == "infrared-api") | .spec.template.spec.containers[0].env[]
    | select(.name == "INFRARED_EXTENSION_ROLES") | .value | from_json' "$out/extensions.yaml")" == \
  '{"back-office":{"admin":["leadership@example.com"],"viewer":["staff@example.com","sales@example.com"]}}' ]]; then
  ok "...which parses, an extension without roles left out"
else bad "INFRARED_EXTENSION_ROLES is not the JSON the API reads"; fi
roles_env='^            - name: INFRARED_EXTENSION_ROLES$'
if [[ "$(objn extensions Deployment infrared-api "$roles_env")" == 1 && "$(grep -cE -- "$roles_env" "$out/extensions.yaml")" == 1 ]]; then
  ok "the roles reach the API alone"
else bad "an extension's roles reach another container, or not the API"; fi
check extensions.yaml "a group's address is in the API's environment and nowhere else" '@example\.com' 1
if [[ "$(ext_data extensions | jq -c '[.["extensions.json"] | fromjson | .[] | keys] | add | unique')" == '["entry","icon","id","title"]' ]]; then
  ok "extensions.json carries no roles: id, title, icon and entry, as before"
else bad "extensions.json carries more than id, title, icon and entry"; fi
# Listing a role changes that extension's check, the API's one variable and the UI's checksum, and nothing else.
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" --set "$support" >"$out/roles-plain.yaml"
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" --set "$support" \
  --set 'ui.extensions[0].roles.agent={support@example.com}' --set api.flags.extensionRoles=true >"$out/roles-fixed.yaml"
helm template infrared "$chart" -n infrared "${slot_fixed[@]}" --set "$support" --set api.flags.extensionRoles=true >"$out/roles-flag.yaml"
roles_diff="$(diff "$out/roles-flag.yaml" "$out/roles-fixed.yaml" || true)"
if [[ "$(grep -cE '^<' <<<"$roles_diff" || true)" == 3 &&
      "$(grep -E '^<' <<<"$roles_diff" | grep -vcE '^< +(auth_request /_ext_auth;|checksum/extensions: [0-9a-f]{64})$' || true)" == 0 &&
      "$(grep -E '^>' <<<"$roles_diff" | grep -vcE '^> *(#.*)?$' || true)" == 9 ]]; then
  ok "listing a role changes that extension's check, the API's one variable and the UI's checksum, and nothing else"
else bad "listing a role for an extension changed more than its check, the API's environment and the UI's checksum"; fi
check roles-fixed.yaml "the rollout flag is a flag like any: api.flags renders it, as a string, with no value of its own" '^  extensionRoles: "true"$' 1
check defaults.yaml "the flag is off by default: no ConfigMap key" 'extensionRoles' 0
if [[ "$(diff "$out/roles-plain.yaml" "$out/roles-flag.yaml" | grep -cE '^[<>]' || true)" -gt 0 &&
      "$(diff "$out/roles-plain.yaml" "$out/roles-flag.yaml" | grep -E '^[<>]' | grep -vcE '^> +extensionRoles: "true"$|^[<>] data:( \{\})?$' || true)" == 0 ]]; then
  ok "the flag alone, with no role listed, changes the flags ConfigMap and nothing nginx or the API's environment reads"
else bad "the flag extensionRoles alone changed more than the flags ConfigMap"; fi
if helm lint --strict "$chart" --set "$support" --set 'ui.extensions[0].roles.agent={support@example.com}' >"$out/lint.log" 2>&1; then
  ok "lint with a role listed for an extension"
else cat "$out/lint.log"; bad "lint with a role listed for an extension"; fi
# roles_json <roles> <groups a role> [shared]: that many roles of that many groups each, as JSON; with shared,
# every role names the same groups.
roles_json() {
  jq -cn --argjson r "$1" --argjson g "$2" --arg shared "${3:-}" \
    '[range(0; $r) as $i | {key: "role\($i)", value: [range(0; $g) | "g\(if $shared == "" then $i else 0 end)-\(.)@example.com"]}] | from_entries'
}
# ext_roles <roles as JSON>: sets ext_args to one extension with those roles, as helm arguments.
ext_roles() {
  ext_args=(--set ui.extensionsProxySecret.existingSecret=infrared-ext-proxy --set-json
    "ui.extensions=[{\"id\":\"support\",\"title\":\"Support\",\"upstream\":\"support.support-prod.svc.cluster.local:80\",\"roles\":$1}]")
}
ext_roles "$(roles_json 4 5)"
if helm template infrared "$chart" -n infrared "${ext_args[@]}" >"$out/roles-twenty.yaml" 2>"$out/refuse.log"; then ok "twenty groups in all render"
else cat "$out/refuse.log"; bad "twenty groups in all do not render"; fi
ext_roles "$(roles_json 8 5 shared)"
if helm template infrared "$chart" -n infrared "${ext_args[@]}" >"$out/roles-shared-groups.yaml" 2>"$out/refuse.log"; then
  ok "a group several roles name counts once: eight roles of the same five groups render"
else cat "$out/refuse.log"; bad "eight roles of the same five groups do not render"; fi
ext_roles "$(roles_json 5 5)"
refuse "more than twenty groups in all fail" "their roles name 25 Workspace groups in all: at most 20" "${ext_args[@]}"
ext_roles "$(roles_json 9 1)"
refuse "nine roles for an extension fail" "at '/ui/extensions/0/roles'" "${ext_args[@]}"
ext_roles '{"admin":[]}'
refuse "a role with no group fails" "at '/ui/extensions/0/roles/admin'" "${ext_args[@]}"
ext_roles '{}'
refuse "roles with no role fail" "at '/ui/extensions/0/roles'" "${ext_args[@]}"
ext_roles '["admin"]'
refuse "roles as a list of words fail: each word names its groups" "at '/ui/extensions/0/roles'" "${ext_args[@]}"
refuse "a role word in capitals fails" "additional properties 'Admin' not allowed" --set "$support" --set 'ui.extensions[0].roles.Admin={a@b.io}'
refuse "a role word with a space fails" "additional properties 'back office' not allowed" --set "$support" \
  --set 'ui.extensions[0].roles.back office={a@b.io}'
refuse "a role's group that is no address fails" "at '/ui/extensions/0/roles/admin/0'" --set "$support" --set 'ui.extensions[0].roles.admin={leaders}'
refuse "a role's group in capitals fails" "at '/ui/extensions/0/roles/admin/0'" --set "$support" \
  --set 'ui.extensions[0].roles.admin={Leaders@Example.com}'
refuse "six groups for a role fail" "at '/ui/extensions/0/roles/admin'" --set "$support" \
  --set 'ui.extensions[0].roles.admin={a@b.io,b@b.io,c@b.io,d@b.io,e@b.io,f@b.io}'
refuse "a group listed twice for a role fails" "at '/ui/extensions/0/roles/admin'" --set "$support" --set 'ui.extensions[0].roles.admin={a@b.io,a@b.io}'
# YAML reads an unquoted on, yes or y as true, and off, no or n as false, so a values file's role word would not be
# the word the extension is sent: both are refused by name, written as YAML or as a string.
cat >"$out/roles-yaml-words.yaml" <<'YAML'
ui:
  extensionsProxySecret:
    existingSecret: infrared-ext-proxy
  extensions:
    - id: support
      title: Support
      upstream: support.support-prod.svc.cluster.local:80
      roles:
        on: [oncall@example.com]
YAML
refuse "an unquoted on for a role word fails: YAML reads it as true" "support has a role named true, which is what YAML makes of" \
  -f "$out/roles-yaml-words.yaml"
ext_roles '{"admin":["a@example.com"],"false":["b@example.com"]}'
refuse "a role named false fails, however it is written" "support has a role named false" "${ext_args[@]}"
# The monthly agent budget a new org gets (api.defaultMonthlyBudgetUSD; infrared-docs-internal ADR 0107): no
# rollout flag, so the default reaches the API, and the API alone; another amount is passed as written, and
# emptied, none is rendered and the API's own 100.00 holds. The schema refuses what the API would refuse at start.
helm template infrared "$chart" -n infrared --set-string api.defaultMonthlyBudgetUSD=250.5 >"$out/budget-set.yaml"
helm template infrared "$chart" -n infrared --set-string api.defaultMonthlyBudgetUSD= >"$out/budget-empty.yaml"
envs budget-set; envs budget-empty
has defaults.env "a new org's monthly budget is 100.00 by default" 'INFRARED_DEFAULT_MONTHLY_BUDGET_USD="100.00"'
has budget-set.env "another monthly budget reaches the API as written" 'INFRARED_DEFAULT_MONTHLY_BUDGET_USD="250.5"'
check budget-empty.env "emptied, no monthly budget is rendered" '^INFRARED_DEFAULT_MONTHLY_BUDGET_USD=' 0
budget_env='^            - name: INFRARED_DEFAULT_MONTHLY_BUDGET_USD$'
if [[ "$(objn defaults Deployment infrared-api "$budget_env")" == 1 && "$(grep -cE -- "$budget_env" "$out/defaults.yaml")" == 1 ]]; then
  ok "the monthly budget reaches the API alone"
else bad "the monthly budget reaches another container, or not the API"; fi
refuse "a monthly budget with three decimals fails" "at '/api/defaultMonthlyBudgetUSD'" --set-string api.defaultMonthlyBudgetUSD=100.001
refuse "a monthly budget with a thousands separator fails" "at '/api/defaultMonthlyBudgetUSD'" --set-string 'api.defaultMonthlyBudgetUSD=1 000'
refuse "a negative monthly budget fails" "at '/api/defaultMonthlyBudgetUSD'" --set-string api.defaultMonthlyBudgetUSD=-5
refuse "a monthly budget given as a number fails" "at '/api/defaultMonthlyBudgetUSD'" --set api.defaultMonthlyBudgetUSD=100
# The edge's proof (api.clientAddressProof.enabled, workspace TODO 473, F4;
# ADR 0066 D2): off by default, nothing gets it; on, with the client address
# header, the API and the operator get the same Secret, <fullname>-edge-proof,
# and no other container, and the extensions' locations clear the header; no
# template renders the Secret, which the API and the operator make. Without
# the header, and with a key the block does not take, the render fails.
proof=(-f "$chart/ci/client-address-proof-values.yaml")
helm template infrared "$chart" -n infrared "${install[@]}" "${proof[@]}" >"$out/proof.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/extensions-values.yaml" "${proof[@]}" >"$out/proof-extensions.yaml"
helm template other "$chart" -n infrared --set fullnameOverride=acme "${proof[@]}" >"$out/proof-other.yaml"
if helm lint --strict "$chart" "${install[@]}" "${proof[@]}" >"$out/lint.log" 2>&1; then ok "lint install with the edge's proof"
else cat "$out/lint.log"; bad "lint install with the edge's proof"; fi
envs proof; envs proof-other
check defaults.env "no edge proof by default" '^INFRARED_EDGE_PROOF_SECRET=' 0
check extensions.yaml "...and the extensions' locations leave the header be" 'X-Infrared-Edge-Proof' 0
has proof.env "the API and the operator get the same Secret, infrared-edge-proof" 'INFRARED_EDGE_PROOF_SECRET="infrared-edge-proof"' 2
has proof.env "...beside the client address header" 'INFRARED_CLIENT_ADDRESS_HEADER="CF-Connecting-IP"'
proof_env='^            - name: INFRARED_EDGE_PROOF_SECRET$'
if [[ "$(objn proof Deployment infrared-api "$proof_env")" == 1 && "$(objn proof Deployment infrared-operator "$proof_env")" == 1 &&
      "$(grep -cE -- "$proof_env" "$out/proof.yaml")" == 2 ]]; then
  ok "...those two alone"
else bad "the edge's proof reaches another container, or not the API and the operator"; fi
has proof-other.env "the Secret follows the release's full name" 'INFRARED_EDGE_PROOF_SECRET="acme-edge-proof"' 2
check proof-extensions.yaml "every extension location clears the edge's proof" '^      proxy_set_header X-Infrared-Edge-Proof "";$' 4
check proof.yaml "no template renders the proof's Secret" '^  name: infrared-edge-proof$' 0
refuse "the edge's proof without a client address header fails" \
  "api.clientAddressProof.enabled needs api.clientAddressHeader" --set api.clientAddressProof.enabled=true
refuse "a key api.clientAddressProof does not take fails" "at '/api/clientAddressProof'" --set api.clientAddressProof.stamp=true

step "Infrared as the OpenID Connect provider of the install's own tools (ADR 0053)"
# Off by default: no provider for the API or the operator. Gitea's sign-in is
# this chart's alone: the ConfigMap infrared-gitea-sign-in, Gitea's settings
# from it (gitea.gitea.additionalConfigFromEnvs, each optional) and the
# post-init step configure-infrared-sign-in. With any of oidc.enabled,
# gitea.browserURL and installation.previews.signInURL unset the ConfigMap holds
# no key, so Gitea keeps its presets and the step ends at once. Gitea's
# ROOT_URL follows gitea.browserURL alone; empty, it is the Service address.
oidc=(--set oidc.enabled=true --set oidc.grafanaURL=https://grafana.example.com/ --set gitea.browserURL=https://gitea.example.com
  --set oidc.mcpURL=https://infrared.example.com/mcp/code/ --set oidc.argocdURL=https://argocd.example.com/)
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" "${oidc[@]}" >"$out/gitea-oidc.yaml"
# Gitea's admin group (oidc.giteaAdminGroup): an org's role in place of
# platform-admin, and none.
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" "${oidc[@]}" \
  --set oidc.giteaAdminGroup=darkshift:org-admin >"$out/gitea-oidc-admin-group.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" "${oidc[@]}" \
  --set oidc.giteaAdminGroup= >"$out/gitea-oidc-no-admin-group.yaml"
# The code tools' address without the provider: the API is told of it, infrared-mcp is not.
helm template infrared "$chart" -n infrared "${install[@]}" --set oidc.mcpURL=https://infrared.example.com/mcp/code \
  >"$out/mcp-url-off.yaml"
# The provider and both addresses, but no sign-in URL among the values: an
# install whose Installation's previews were set by hand.
helm template infrared "$chart" -n infrared "${adopted[@]}" -f "$chart/ci/gitea-adopted-values.yaml" "${oidc[@]}" \
  >"$out/gitea-oidc-no-sign-in-url.yaml"
# localred's own list of Gitea's settings from the environment, which replaces
# this chart's (Helm replaces lists): its ROOT_URL from its own ConfigMap.
localred_envs='[{"name":"GITEA__SERVER__ROOT_URL","valueFrom":{"configMapKeyRef":{"name":"localred-gitea","key":"ROOT_URL","optional":true}}}]'
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" --set-json "gitea.gitea.additionalConfigFromEnvs=$localred_envs" \
  >"$out/gitea-localred.yaml"
if helm lint --strict "$chart" "${install[@]}" "${gitea[@]}" "${oidc[@]}" >"$out/lint.log" 2>&1; then
  ok "lint install with the provider, Grafana's, Argo CD's and Gitea's addresses"
else cat "$out/lint.log"; bad "lint install with the provider, Grafana's, Argo CD's and Gitea's addresses"; fi
envs gitea-oidc
check defaults.env "no provider and no Grafana or Argo CD address by default" '^INFRARED_OIDC' 0
check gitea.env "...nor with Gitea alone" '^INFRARED_OIDC' 0
check identity.env "...nor with Gitea's browser address alone" '^INFRARED_OIDC' 0
has gitea-oidc.env "the provider on, for the API and the operator" 'INFRARED_OIDC="true"' 2
has gitea-oidc.env "Grafana's address for both, its trailing slash trimmed" 'INFRARED_OIDC_GRAFANA_URL="https://grafana.example.com"' 2
# Argo CD's address (workspace TODO 364): the API's client argocd, and the
# operator's ArgoCDURL, which the gitops template signs people in to Argo CD with.
has gitea-oidc.env "Argo CD's address for both, its trailing slash trimmed" 'INFRARED_OIDC_ARGOCD_URL="https://argocd.example.com"' 2
for d in infrared-api infrared-operator; do
  if [[ "$(objn gitea-oidc Deployment "$d" '^            - name: INFRARED_OIDC(_GRAFANA_URL|_ARGOCD_URL)?$')" == 3 ]]; then
    ok "$d gets INFRARED_OIDC, INFRARED_OIDC_GRAFANA_URL and INFRARED_OIDC_ARGOCD_URL"
  else bad "$d lacks INFRARED_OIDC, INFRARED_OIDC_GRAFANA_URL or INFRARED_OIDC_ARGOCD_URL"; fi
done
if [[ "$(objn gitea-oidc Deployment infrared-operator 'INFRARED_GITEA_BROWSER_URL')" == 0 ]]; then
  ok "the operator gets no Gitea browser address: Gitea's sign-in is this chart's alone"
else bad "the operator gets INFRARED_GITEA_BROWSER_URL"; fi
# oidc.mcpURL: the public client mcp for the API, and the signed-in code tools for
# infrared-mcp, which only the provider being on turns on.
check defaults.env "no code tools' address by default" '^INFRARED_(OIDC_MCP_URL|MCP_CODE_URL)=' 0
has gitea-oidc.env "the code tools' address for the API, its trailing slash trimmed" 'INFRARED_OIDC_MCP_URL="https://infrared.example.com/mcp/code"'
has gitea-oidc.env "...and for infrared-mcp" 'INFRARED_MCP_CODE_URL="https://infrared.example.com/mcp/code"'
for pair in infrared-api:INFRARED_OIDC_MCP_URL infrared-mcp:INFRARED_MCP_CODE_URL; do
  if [[ "$(objn gitea-oidc Deployment "${pair%%:*}" "^            - name: ${pair#*:}\$")" == 1 ]]; then ok "${pair%%:*} gets ${pair#*:}"
  else bad "${pair%%:*} lacks ${pair#*:}"; fi
done
if [[ "$(objn gitea-oidc Deployment infrared-operator 'INFRARED_(OIDC_MCP_URL|MCP_CODE_URL)')" == 0 ]]; then
  ok "the operator gets no code tools' address"
else bad "the operator gets a code tools' address"; fi
envs mcp-url-off
has mcp-url-off.env "with the provider off, the API still knows the address" 'INFRARED_OIDC_MCP_URL="https://infrared.example.com/mcp/code"'
check mcp-url-off.env "...and infrared-mcp serves nothing signed in" '^INFRARED_MCP_CODE_URL=' 0

# The ConfigMap: its keys only with the provider, Gitea's address and the sign-in URL.
signin_data() {
  yq -o json -I0 'select(.kind == "ConfigMap" and .metadata.name == "infrared-gitea-sign-in") | .data' "$out/$1.yaml" | jq -S -c .
}
want_signin='{"ENABLED":"true","DISCOVERY_URL":"https://infrared.example.com/api/v1/oidc/.well-known/openid-configuration","ADMIN_GROUP":"platform-admin",
  "service.DISABLE_REGISTRATION":"false","service.ALLOW_ONLY_EXTERNAL_REGISTRATION":"true","service.SHOW_REGISTRATION_BUTTON":"false",
  "oauth2_client.ENABLE_AUTO_REGISTRATION":"true","oauth2_client.USERNAME":"nickname","oauth2_client.ACCOUNT_LINKING":"disabled",
  "oauth2_client.UPDATE_AVATAR":"false","openid.ENABLE_OPENID_SIGNIN":"false","openid.ENABLE_OPENID_SIGNUP":"false",
  "session.SESSION_LIFE_TIME":"43200","security.LOGIN_REMEMBER_DAYS":"1"}'
if [[ "$(signin_data gitea-oidc)" == "$(jq -S -c . <<<"$want_signin")" ]]; then
  ok "with all three, infrared-gitea-sign-in turns sign-in on at Infrared's discovery, registration through it alone"
else bad "infrared-gitea-sign-in is $(signin_data gitea-oidc)"; fi
admin_group() { jq -r 'if has("ADMIN_GROUP") then .ADMIN_GROUP else "absent" end' <<<"$(signin_data "$1")"; }
if [[ "$(admin_group gitea-oidc-admin-group)" == darkshift:org-admin && "$(admin_group gitea-oidc-no-admin-group)" == "" ]]; then
  ok "ADMIN_GROUP is oidc.giteaAdminGroup: platform-admin by default, an org's role, or empty for none"
else bad "ADMIN_GROUP is '$(admin_group gitea-oidc-admin-group)' and '$(admin_group gitea-oidc-no-admin-group)', want darkshift:org-admin and empty"; fi
for f in gitea gitea-adopted identity backups restore gitea-oidc-no-sign-in-url gitea-localred; do
  if [[ "$(signin_data "$f")" == "{}" ]]; then ok "$f: infrared-gitea-sign-in holds no key, so Gitea keeps its presets"
  else bad "$f: infrared-gitea-sign-in is '$(signin_data "$f")', want {}"; fi
done

# Gitea's ROOT_URL, and its settings from that ConfigMap: each optional, each
# named after the key it reads, and every setting the ConfigMap holds read.
# gitea_init <render> <init container> <yq expression>: the expression on that
# init container of Gitea's Deployment, as sorted JSON. The Deployment is cut out
# first: yq collects an empty array from every other document.
gitea_init() {
  yq 'select(.kind == "Deployment" and .metadata.name == "gitea")' "$out/$1.yaml" \
    | yq -o json -I0 ".spec.template.spec.initContainers[] | select(.name == \"$2\") | $3" - | jq -S -c .
}
root_url() { gitea_init "$1" init-app-ini '.env[] | select(.name == "GITEA__SERVER__ROOT_URL") | .value' | jq -r .; }
if [[ "$(root_url gitea)" == "$gitea_url/" && "$(root_url gitea-adopted)" == "$gitea_url/" ]]; then
  ok "without gitea.browserURL, Gitea's ROOT_URL is its Service address, as before"
else bad "without gitea.browserURL, Gitea's ROOT_URL is '$(root_url gitea)'"; fi
if [[ "$(root_url gitea-oidc)" == https://gitea.example.com/ && "$(root_url identity)" == https://git.example.com/ ]]; then
  ok "Gitea's ROOT_URL follows gitea.browserURL, with a trailing slash, with the provider or without"
else bad "Gitea's ROOT_URL is '$(root_url gitea-oidc)' and '$(root_url identity)', want the browser addresses with a slash"; fi
settings="$(gitea_init gitea init-app-ini '[.env[] | select(.valueFrom.configMapKeyRef.name == "infrared-gitea-sign-in")]')"
wrong=""
while IFS=' ' read -r name key optional; do
  rest="${name#GITEA__}"
  section="$(tr '[:upper:]' '[:lower:]' <<<"${rest%%__*}")"
  [[ "$key" == "$section.${rest#*__}" && "$optional" == true ]] || wrong="$wrong $name"
done < <(jq -r '.[] | "\(.name) \(.valueFrom.configMapKeyRef.key) \(.valueFrom.configMapKeyRef.optional)"' <<<"$settings")
read_keys="$(jq -r '[.[].valueFrom.configMapKeyRef.key] | sort | join(" ")' <<<"$settings")"
held_keys="$(jq -r '[keys[] | select(. != "ENABLED" and . != "DISCOVERY_URL" and . != "ADMIN_GROUP")] | sort | join(" ")' <<<"$want_signin")"
if [[ -z "$wrong" && "$read_keys" == "$held_keys" ]]; then
  ok "Gitea reads each of the ConfigMap's $(jq length <<<"$settings") settings, optional, by its section and key"
else bad "Gitea's settings from infrared-gitea-sign-in are wrong:$wrong (reads '$read_keys', the ConfigMap holds '$held_keys')"; fi
got="$(gitea_init gitea-localred init-app-ini '[.env[] | select(.name | test("^GITEA__"))]')"
if [[ "$got" == "$(jq -S -c . <<<"$localred_envs")" ]]; then
  ok "an install's own additionalConfigFromEnvs list replaces this chart's (localred's: its ROOT_URL from its ConfigMap, no sign-in setting)"
else bad "with localred's list, Gitea's settings from the environment are $got"; fi

# The sign-in step: after the gitea chart's own, with configure-gitea's image,
# env, mounts, securityContext and resources, so a gitea chart upgrade that
# changes them fails here; the client's Secret an optional volume only it
# mounts; and no OAuth source of the gitea chart's own (gitea.gitea.oauth),
# whose configure-gitea would stop Gitea's start whenever Infrared's discovery
# did not answer.
base_env='[.env[] | select(.name == "GITEA_APP_INI" or .name == "GITEA_CUSTOM" or .name == "GITEA_WORK_DIR" or .name == "GITEA_TEMP" or .name == "HOME")]'
base_mounts='[.volumeMounts[] | select(.name == "temp" or .name == "data")]'
for f in gitea gitea-adopted gitea-oidc; do
  differ=""
  for e in .image .imagePullPolicy .securityContext .resources "$base_env" "$base_mounts"; do
    a="$(gitea_init "$f" configure-gitea "$e")"; b="$(gitea_init "$f" configure-infrared-sign-in "$e")"
    [[ -n "$a" && "$a" != null && "$a" != '[]' && "$a" == "$b" ]] || differ="$differ $e"
  done
  if [[ -z "$differ" && "$(gitea_init "$f" configure-infrared-sign-in "$base_env" | jq length)" == 5 ]]; then
    ok "$f: configure-infrared-sign-in has configure-gitea's image, env, mounts, securityContext and resources"
  else bad "$f: configure-infrared-sign-in differs from configure-gitea in:$differ"; fi
done
if [[ "$(yq 'select(.kind == "Deployment" and .metadata.name == "gitea") | .spec.template.spec.initContainers[-1].name' "$out/gitea.yaml")" \
    == configure-infrared-sign-in ]]; then
  ok "configure-infrared-sign-in runs after the gitea chart's own init containers"
else bad "configure-infrared-sign-in is not Gitea's last init container"; fi
got="$(gitea_init gitea configure-infrared-sign-in '[.env[] | select(.valueFrom) | .valueFrom.configMapKeyRef + {"env": .name}]')"
want='[{"env":"INFRARED_SIGN_IN","key":"ENABLED","name":"infrared-gitea-sign-in","optional":true},
  {"env":"INFRARED_SIGN_IN_DISCOVERY_URL","key":"DISCOVERY_URL","name":"infrared-gitea-sign-in","optional":true},
  {"env":"INFRARED_SIGN_IN_ADMIN_GROUP","key":"ADMIN_GROUP","name":"infrared-gitea-sign-in","optional":true}]'
if [[ "$got" == "$(jq -S -c . <<<"$want")" ]]; then ok "the step reads ENABLED, DISCOVERY_URL and ADMIN_GROUP from the ConfigMap, optional"
else bad "the step's env from the ConfigMap is $got"; fi
vol="$(yq -o json -I0 'select(.kind == "Deployment" and .metadata.name == "gitea") | .spec.template.spec.volumes[]
  | select(.name == "infrared-oidc-gitea") | .secret' "$out/gitea.yaml" | jq -S -c .)"
users="$(yq 'select(.kind == "Deployment" and .metadata.name == "gitea")' "$out/gitea.yaml" \
  | yq '.spec.template.spec | [.initContainers[], .containers[]][] | select(.volumeMounts[] | .name == "infrared-oidc-gitea") | .name' - \
  | sort -u | tr '\n' ' ')"
if [[ "$vol" == '{"defaultMode":288,"optional":true,"secretName":"infrared-oidc-gitea"}' && "$users" == "configure-infrared-sign-in " ]]; then
  ok "the client's Secret infrared-oidc-gitea is an optional volume, mounted by the sign-in step alone"
else bad "the volume infrared-oidc-gitea is $vol, mounted by '$users'"; fi
for f in gitea gitea-adopted gitea-oidc gitea-oidc-no-sign-in-url gitea-localred identity backups restore; do
  check "$f.yaml" "$f: no OAuth source of the gitea chart's own, and no GITEA_OAUTH_ variable" 'GITEA_OAUTH_|checksum/oauth_' 0
done
check gitea-oidc.yaml "...configure-gitea registers none" "echo 'no oauth configuration\.\.\. skipping\.'" 1

# The step's script, against stand-ins for curl, gitea and timeout: off, it ends
# at once and calls nothing; on, it waits for the client's Secret and Infrared's
# discovery, then adds or updates the source "infrared" with ADR 0053's flags;
# whatever happens it exits 0, and it never prints the client's secret. The
# test shortens the two-minute wait.
sign_in="$out/sign-in"
# Empty at every run: a client's files left by the last run would answer the
# "not yet written" case below.
rm -rf "$sign_in"
mkdir -p "$sign_in/bin" "$sign_in/client"
gitea_init gitea-oidc configure-infrared-sign-in '.args[0]' | jq -r . \
  | sed -e "s#^client=/infrared-oidc-gitea\$#client=$sign_in/client#" -e 's/+ 120 ))/+ 3 ))/' -e 's/sleep 5$/sleep 1/' >"$sign_in/step.sh"
cat >"$sign_in/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s' "${STUB_CODE:-200}"
EOF
cat >"$sign_in/bin/gitea" <<'EOF'
#!/usr/bin/env bash
echo "gitea $*" >>"$STUB_LOG"
case "$*" in
  "admin auth list --vertical-bars")
    printf 'a warning first\nID   |Name      |Type    |Enabled\n'
    if [[ -n "${STUB_ID:-}" ]]; then printf '%s    |infrared  |OAuth2  |true\n' "$STUB_ID"; fi ;;
  "admin auth add-oauth"* | "admin auth update-oauth"*)
    if [[ -n "${STUB_FAIL:-}" ]]; then echo "Command error: refused, with $(cat "$STUB_CLIENT/secret") in it"; exit 1; fi ;;
  *) exit 3 ;;
esac
EOF
printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' >"$sign_in/bin/timeout"
chmod +x "$sign_in/bin/curl" "$sign_in/bin/gitea" "$sign_in/bin/timeout"
discovery=https://infrared.example.com/api/v1/oidc/.well-known/openid-configuration
signin_case() { # signin_case <description> <output regex> [env...]
  local desc="$1" want="$2"; shift 2
  : >"$sign_in/log"
  if step_out="$(env PATH="$sign_in/bin:$PATH" STUB_LOG="$sign_in/log" STUB_CLIENT="$sign_in/client" "$@" bash "$sign_in/step.sh" 2>&1)"; then
    if grep -qE -- "$want" <<<"$step_out"; then ok "sign-in step: $desc"; else bad "sign-in step: $desc: $step_out"; fi
  else bad "sign-in step: $desc: exited non-zero: $step_out"; fi
}
if grep -q "^client=$sign_in/client\$" "$sign_in/step.sh" && grep -q '+ 3 ))' "$sign_in/step.sh" && grep -q 'sleep 1$' "$sign_in/step.sh"; then
  signin_case "off, it ends at once" 'Infrared sign-in is off'
  if [[ -s "$sign_in/log" ]]; then bad "sign-in step: off, it called gitea"; fi
  signin_case "on, the Secret not yet written: it waits, then Gitea starts without" \
    "WARNING: the Secret infrared-oidc-gitea or Infrared's discovery .* was not ready within 120 seconds" \
    INFRARED_SIGN_IN=true INFRARED_SIGN_IN_DISCOVERY_URL="$discovery"
  printf 'gitea' >"$sign_in/client/key"; printf 'ci-client-secret' >"$sign_in/client/secret"
  signin_case "on, Infrared's discovery down" 'was not ready within 120 seconds' \
    INFRARED_SIGN_IN=true INFRARED_SIGN_IN_DISCOVERY_URL="$discovery" STUB_CODE=000
  signin_case "on and ready: it adds the source" 'added the OAuth2 source infrared' \
    INFRARED_SIGN_IN=true INFRARED_SIGN_IN_DISCOVERY_URL="$discovery"
  has sign-in/log "...as ADR 0053 names it: openidConnect at the discovery, the client gitea, platform-admin as site admins while the ConfigMap names no admin group, a platform-org role required" \
    "gitea admin auth add-oauth --name infrared --provider openidConnect --key gitea --secret ci-client-secret --auto-discover-url $discovery --group-claim-name groups --admin-group platform-admin --required-claim-name infrared_platform_role --scopes openid --scopes email --scopes profile"
  signin_case "on, with an admin group: it says whose claim makes a site admin" 'site admins: whoever.s claim groups holds darkshift:org-admin' \
    INFRARED_SIGN_IN=true INFRARED_SIGN_IN_DISCOVERY_URL="$discovery" INFRARED_SIGN_IN_ADMIN_GROUP=darkshift:org-admin
  has sign-in/log "...and passes that group as the source's admin group" \
    "gitea admin auth add-oauth --name infrared --provider openidConnect --key gitea --secret ci-client-secret --auto-discover-url $discovery --group-claim-name groups --admin-group darkshift:org-admin --required-claim-name infrared_platform_role --scopes openid --scopes email --scopes profile"
  signin_case "on, the admin group empty: no site admins from the claim" 'site admins: none from the claim groups' \
    INFRARED_SIGN_IN=true INFRARED_SIGN_IN_DISCOVERY_URL="$discovery" INFRARED_SIGN_IN_ADMIN_GROUP= STUB_ID=7
  has sign-in/log "...and clears the source's admin group, so Gitea changes no admin flag at sign-in" \
    "gitea admin auth update-oauth --id 7 --name infrared --provider openidConnect --key gitea --secret ci-client-secret --auto-discover-url $discovery --group-claim-name groups --admin-group  --required-claim-name infrared_platform_role --scopes openid --scopes email --scopes profile"
  signin_case "on, the source there: it updates it by its ID" 'updated the OAuth2 source infrared \(7\)' \
    INFRARED_SIGN_IN=true INFRARED_SIGN_IN_DISCOVERY_URL="$discovery" STUB_ID=7
  check sign-in/log "...by its ID" '^gitea admin auth update-oauth --id 7 --name infrared ' 1
  signin_case "on, Gitea refuses: Gitea starts without, its answer shown with the secret redacted" \
    'Command error: refused, with <redacted> in it' INFRARED_SIGN_IN=true INFRARED_SIGN_IN_DISCOVERY_URL="$discovery" STUB_FAIL=1
  if grep -q 'ci-client-secret' <<<"$step_out"; then bad "sign-in step: it printed the client's secret"
  else ok "sign-in step: it never prints the client's secret"; fi
else bad "sign-in step: its script no longer has the lines this test shortens"; fi

refuse "a Grafana address over plain http, other than localhost, fails" "at '/oidc/grafanaURL'" \
  --set oidc.grafanaURL=http://grafana.example.com
refuse "a Grafana address with a user fails" "at '/oidc/grafanaURL'" --set oidc.grafanaURL=https://someone@grafana.example.com
refuse "an Argo CD address over plain http, other than localhost, fails" "at '/oidc/argocdURL'" \
  --set oidc.argocdURL=http://argocd.example.com
refuse "an Argo CD address with a user fails" "at '/oidc/argocdURL'" --set oidc.argocdURL=https://someone@argocd.example.com
refuse "an Argo CD address with a query fails" "at '/oidc/argocdURL'" --set 'oidc.argocdURL=https://argocd.example.com/?sso=1'
refuse "a key under oidc the chart does not know fails" "at '/oidc'" --set oidc.issuer=https://infrared.example.com
# Gitea's admin group: a value the claim groups never holds would take every
# site admin's flag away at their next sign-in, so the render fails instead.
refuse "a misspelled admin group fails" "at '/oidc/giteaAdminGroup'" --set oidc.giteaAdminGroup=platform-admins
refuse "an admin group with a role the claim never holds fails" "at '/oidc/giteaAdminGroup'" \
  --set oidc.giteaAdminGroup=darkshift:owner
refuse "an admin group in capitals fails" "at '/oidc/giteaAdminGroup'" --set oidc.giteaAdminGroup=Darkshift:org-admin
refuse "a code tools' address over plain http, other than localhost, fails" "at '/oidc/mcpURL'" \
  --set oidc.mcpURL=http://infrared.example.com/mcp/code
refuse "a code tools' address outside /mcp/ fails" "at '/oidc/mcpURL'" --set oidc.mcpURL=https://infrared.example.com/code
refuse "a code tools' address at /mcp itself fails" "at '/oidc/mcpURL'" --set oidc.mcpURL=https://infrared.example.com/mcp

step "umbrella chart (ADR 0038)"
# An umbrella wraps this chart: its version is the control plane's, and its pins hand no override on.
helm template infrared "$chart" -n infrared --set global.deployedChart.version=0.1.0-rc.147 \
  --set operator.image.tag=v0.1.0-rc.147 --set operator.image.digest=sha256:1111111111111111111111111111111111111111111111111111111111111111 \
  --set nameOverride=infrared >"$out/umbrella.yaml"
envv() { awk -v n="$2" '$0 ~ "- name: "n"$" {getline; sub(/^ *value: /, ""); gsub(/"/, ""); print; exit}' "$out/$1.yaml"; }
if [[ "$(envv umbrella INFRARED_CHART_VERSION)" == 0.1.0-rc.147 ]]; then ok "under an umbrella, INFRARED_CHART_VERSION is the umbrella's version"
else bad "INFRARED_CHART_VERSION under an umbrella is '$(envv umbrella INFRARED_CHART_VERSION)', not 0.1.0-rc.147"; fi
if [[ "$(envv defaults INFRARED_CHART_VERSION)" == "$(awk '/^version:/{print $2}' "$chart/Chart.yaml")" ]]; then ok "alone, INFRARED_CHART_VERSION is the chart's own"
else bad "INFRARED_CHART_VERSION alone is '$(envv defaults INFRARED_CHART_VERSION)'"; fi
if ! grep -q '"operator"' <<<"$(envv umbrella INFRARED_IMAGES)"; then ok "under an umbrella, the operator's pin is no override"
else bad "under an umbrella INFRARED_IMAGES still hands on the operator's pin: $(envv umbrella INFRARED_IMAGES)"; fi
if grep -q 'sha256:1111' "$out/umbrella.yaml" && grep -q '^  name: infrared-operator$' "$out/umbrella.yaml"; then ok "the umbrella's pin is rendered, and names stay infrared-*"
else bad "the umbrella render lacks its pin or renamed the operator"; fi
if [[ "$(envv umbrella INFRARED_VERSION)" == v0.1.0-rc.147 ]]; then ok "under an umbrella, INFRARED_VERSION is v<umbrella version>"
else bad "INFRARED_VERSION under an umbrella is '$(envv umbrella INFRARED_VERSION)'"; fi
# Under an umbrella the operator learns the name it wraps this chart by, so an
# install from the umbrella nests the infrared Application's values from its
# first hydration; alone, nothing.
if [[ "$(envv umbrella INFRARED_CHART_SUBCHART)" == "$(awk '/^name:/{print $2}' "$chart/Chart.yaml")" ]]; then
  ok "under an umbrella, INFRARED_CHART_SUBCHART is this chart's name"
else bad "INFRARED_CHART_SUBCHART under an umbrella is '$(envv umbrella INFRARED_CHART_SUBCHART)'"; fi
if ! grep -q 'INFRARED_CHART_SUBCHART' "$out/defaults.yaml"; then ok "alone, no INFRARED_CHART_SUBCHART"
else bad "the chart alone hands on INFRARED_CHART_SUBCHART"; fi
if [[ "$(awk '/^name:/{print $2}' "$chart/Chart.yaml")" == infrared-core ]] && grep -q '^  name: infrared$' "$out/defaults.yaml" && ! grep -q 'name: infrared-core' "$out/defaults.yaml"; then
  ok "the chart is infrared-core, and what it renders is still named infrared"
else bad "the chart's name leaks into what it renders"; fi

step "copies of a zone's volume (zoneVolumeBackups, ADR 0109)"
check defaults.yaml "off by default: the operator and the API hear nothing of volume copies" 'INFRARED_ZONE_VOLUME_BACKUPS|INFRARED_VOLUME_COPIES' 0
vc=(--set zoneVolumeBackups.enabled=true --set zoneVolumeBackups.bucketPrefix=copies --set zoneVolumeBackups.endpoint=https://storage.googleapis.com --set zoneVolumeBackups.location=us-central1)
helm template infrared "$chart" -n infrared "${vc[@]}" >"$out/volume-copies.yaml"
if [[ "$(envv volume-copies INFRARED_ZONE_VOLUME_BACKUPS)" == true ]]; then ok "on: the operator makes copies (INFRARED_ZONE_VOLUME_BACKUPS)"
else bad "INFRARED_ZONE_VOLUME_BACKUPS is '$(envv volume-copies INFRARED_ZONE_VOLUME_BACKUPS)', want true"; fi
apienv() {
  yq -N -r "select(.kind == \"Deployment\" and .metadata.name == \"infrared-api\") | .spec.template.spec.containers[]
    | select(.name == \"api\") | .env[] | select(.name == \"$2\") | .value" "$out/$1.yaml"
}
want_copies='{"bucketPrefix":"copies","endpoint":"https://storage.googleapis.com","location":"us-central1","orgs":"","region":""}'
if [[ "$(apienv volume-copies INFRARED_VOLUME_COPIES)" == "$want_copies" ]]; then ok "on: the API is handed the buckets' prefix and place as the JSON it reads"
else bad "INFRARED_VOLUME_COPIES is '$(apienv volume-copies INFRARED_VOLUME_COPIES)'"; fi
check volume-copies.yaml "no key with Google's endpoint: the API reaches the bucket as its ServiceAccount" 'INFRARED_VOLUME_COPIES_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)' 0
check volume-copies.yaml "no address and no image of its own unless the install names them" 'INFRARED_ZONE_VOLUME_BACKUPS_(API_URL|IMAGE)' 0
helm template infrared "$chart" -n infrared "${vc[@]}" --set zoneVolumeBackups.endpoint=http://seaweedfs-s3.stores.svc:8333 \
  --set zoneVolumeBackups.keySecret=volume-copies-s3 --set zoneVolumeBackups.region=local --set zoneVolumeBackups.location= \
  --set zoneVolumeBackups.apiURL=https://infrared.example.com/api/ --set zoneVolumeBackups.image=registry.example.com/infrared-operator:v1 >"$out/volume-copies-s3.yaml"
got="$(yq -N -o json -I0 'select(.kind == "Deployment" and .metadata.name == "infrared-api") | .spec.template.spec.containers[]
  | select(.name == "api") | .env[] | select(.name | test("^INFRARED_VOLUME_COPIES_")) | .valueFrom.secretKeyRef' "$out/volume-copies-s3.yaml" | jq -S -s -c .)"
if [[ "$got" == '[{"key":"AWS_ACCESS_KEY_ID","name":"volume-copies-s3"},{"key":"AWS_SECRET_ACCESS_KEY","name":"volume-copies-s3"}]' ]]; then
  ok "an S3 key comes from the named Secret, never from a value"
else bad "the API's key for the copies' bucket is $got"; fi
if [[ "$(apienv volume-copies-s3 INFRARED_VOLUME_COPIES | jq -c '[.bucketPrefix, .region, .location]')" == '["copies","local",""]' ]]; then ok "an S3 endpoint's region reaches the API, and no place is asked of it"
else bad "INFRARED_VOLUME_COPIES is '$(apienv volume-copies-s3 INFRARED_VOLUME_COPIES)'"; fi
if [[ "$(envv volume-copies-s3 INFRARED_ZONE_VOLUME_BACKUPS_API_URL)" == https://infrared.example.com/api \
   && "$(envv volume-copies-s3 INFRARED_ZONE_VOLUME_BACKUPS_IMAGE)" == registry.example.com/infrared-operator:v1 ]]; then
  ok "the API's address for a zone and the Job's image handed to the operator"
else bad "the address is '$(envv volume-copies-s3 INFRARED_ZONE_VOLUME_BACKUPS_API_URL)', the image '$(envv volume-copies-s3 INFRARED_ZONE_VOLUME_BACKUPS_IMAGE)'"; fi
helm template infrared "$chart" -n infrared "${vc[@]}" --set zoneVolumeBackups.orgs=named >"$out/volume-copies-named.yaml"
if [[ "$(envv volume-copies-named INFRARED_ZONE_VOLUME_BACKUPS_ORGS)" == named && "$(apienv volume-copies-named INFRARED_VOLUME_COPIES | jq -r .orgs)" == named ]]; then
  ok "orgs: named reaches the operator and the API alike"
else bad "orgs: named reaches the operator as '$(envv volume-copies-named INFRARED_ZONE_VOLUME_BACKUPS_ORGS)' and the API as '$(apienv volume-copies-named INFRARED_VOLUME_COPIES)'"; fi
check volume-copies.yaml "no orgs setting for the operator unless the install names one" 'INFRARED_ZONE_VOLUME_BACKUPS_ORGS' 0
if helm template infrared "$chart" -n infrared --set zoneVolumeBackups.enabled=true >/dev/null 2>&1; then bad "on with no bucket prefix is accepted"
else ok "on with no bucket prefix or endpoint is refused"; fi
if helm template infrared "$chart" -n infrared --set zoneVolumeBackups.enabled=true --set zoneVolumeBackups.bucketPrefix=copies --set zoneVolumeBackups.endpoint=https://storage.googleapis.com >/dev/null 2>&1; then
  bad "Google's endpoint with no location is accepted"
else ok "Google's endpoint with no location is refused"; fi
if helm template infrared "$chart" -n infrared "${vc[@]}" --set zoneVolumeBackups.apiURL=http://infrared-api.infrared.svc:8080 >/dev/null 2>&1; then
  ok "an http address of a Service in the cluster is accepted for the API"
else bad "zoneVolumeBackups.apiURL=http://infrared-api.infrared.svc:8080 is refused"; fi
for bad_set in apiURL=http://infrared.example.com/api apiURL=http://evil.svc.example.com apiURL=http://infrared-api.infrared.svc@evil.com endpoint=https://storage.googleapis.com/path bucketPrefix=Copies bucketPrefix=ab bucket=copies orgQuotaGi=5 keySecret=Not_A_Name orgs=some nope=1; do
  if helm template infrared "$chart" -n infrared "${vc[@]}" --set "zoneVolumeBackups.$bad_set" >/dev/null 2>&1; then bad "zoneVolumeBackups.$bad_set is accepted"
  else ok "zoneVolumeBackups.$bad_set is refused"; fi
done
if grep -q 'volumeCopies' "$chart/crds/infrared.darkshift.io_products.yaml" && grep -q 'backup:' "$chart/crds/infrared.darkshift.io_products.yaml" \
   && grep -q 'keepDays' "$chart/crds/infrared.darkshift.io_organizations.yaml"; then
  ok "the CRDs carry a volume's backup, its copies' status and the org's limits on them"
else bad "the Product CRD has no volume backup or volumeCopies status: run make sync-operator"; fi

step "the network service (networkService.mode, ADR 0099)"
# Empty by default: nothing handed to the operator or the API. Set: its mode, to
# both, and the operator may write an org's Gateway, routes and EnvoyProxy.
helm template infrared "$chart" -n infrared --set networkService.mode=loadBalancer >"$out/network-service.yaml"
check defaults.yaml "the network service handed to nobody by default" 'INFRARED_NETWORK_SERVICE' 0
opnet() {
  yq -N -r 'select(.kind == "Deployment" and .metadata.name == "infrared-operator") | .spec.template.spec.containers[]
    | select(.name == "operator") | .env[] | select(.name == "INFRARED_NETWORK_SERVICE") | .value' "$out/network-service.yaml"
}
if [[ "$(opnet)" == loadBalancer ]]; then ok "the mode handed to the operator (INFRARED_NETWORK_SERVICE)"
else bad "the operator's INFRARED_NETWORK_SERVICE is '$(opnet)', want loadBalancer"; fi
if [[ "$(apienv network-service INFRARED_NETWORK_SERVICE)" == loadBalancer ]]; then ok "and to the API, which tells each org the install has it"
else bad "the API's INFRARED_NETWORK_SERVICE is '$(apienv network-service INFRARED_NETWORK_SERVICE)', want loadBalancer"; fi
if helm template infrared "$chart" -n infrared --set networkService.mode=on >/dev/null 2>&1; then bad "a mode that is neither loadBalancer nor nodePort is accepted"
else ok "a mode that is neither loadBalancer nor nodePort is refused"; fi
helm template infrared "$chart" -n infrared --set networkService.mode=loadBalancer --set networkService.maxPortsPerOrg=5 >"$out/network-service-cap.yaml"
check defaults.yaml "no cap on an org's ports by default" 'INFRARED_NETWORK_SERVICE_MAX_PORTS' 0
if [[ "$(envv network-service-cap INFRARED_NETWORK_SERVICE_MAX_PORTS)" == 5 ]]; then ok "the cap handed to the operator (INFRARED_NETWORK_SERVICE_MAX_PORTS)"
else bad "INFRARED_NETWORK_SERVICE_MAX_PORTS is '$(envv network-service-cap INFRARED_NETWORK_SERVICE_MAX_PORTS)', want 5"; fi
if helm template infrared "$chart" -n infrared --set networkService.maxPortsPerOrg=-1 >/dev/null 2>&1; then bad "a negative cap is accepted"
else ok "a negative cap is refused"; fi
helm template infrared "$chart" -n infrared --set networkService.mode=loadBalancer --set networkService.loadBalancerClass=networking.gke.io/l4-regional-external >"$out/network-service-class.yaml"
check defaults.yaml "no load balancer class by default" 'INFRARED_NETWORK_SERVICE_LOAD_BALANCER_CLASS' 0
if [[ "$(envv network-service-class INFRARED_NETWORK_SERVICE_LOAD_BALANCER_CLASS)" == networking.gke.io/l4-regional-external ]]; then ok "the load balancer class handed to the operator"
else bad "INFRARED_NETWORK_SERVICE_LOAD_BALANCER_CLASS is '$(envv network-service-class INFRARED_NETWORK_SERVICE_LOAD_BALANCER_CLASS)'"; fi
helm template infrared "$chart" -n infrared --set networkService.mode=loadBalancer --set networkService.names=true >"$out/network-service-names.yaml"
check defaults.yaml "no name for an org's entry by default" 'INFRARED_NETWORK_SERVICE_NAMES' 0
if [[ "$(envv network-service-names INFRARED_NETWORK_SERVICE_NAMES)" == true ]]; then ok "entry names handed to the operator (INFRARED_NETWORK_SERVICE_NAMES)"
else bad "INFRARED_NETWORK_SERVICE_NAMES is '$(envv network-service-names INFRARED_NETWORK_SERVICE_NAMES)', want true"; fi
check defaults.yaml "the operator may write TCP and UDP routes" '^  - tcproutes$' 1
check defaults.yaml "the operator may write an org's EnvoyProxy" '^  - envoyproxies$' 1

step "files on a request (api.requestFiles, ADR 0103)"
# The API takes the org's quota and the days a request's files are kept; the
# rollout flag requestFiles is the API's, never a value here.
if [[ "$(envv defaults INFRARED_REQUEST_FILES_ORG_QUOTA)" == 10Gi && "$(envv defaults INFRARED_REQUEST_FILES_KEEP_DAYS)" == 30 ]]; then
  ok "the API keeps request files to 10Gi an org, 30 days after the Change, by default"
else bad "request files: quota '$(envv defaults INFRARED_REQUEST_FILES_ORG_QUOTA)', days '$(envv defaults INFRARED_REQUEST_FILES_KEEP_DAYS)'"; fi
helm template infrared "$chart" -n infrared --set api.requestFiles.orgQuota=50Gi --set api.requestFiles.keepDays=7 >"$out/request-files.yaml"
if [[ "$(envv request-files INFRARED_REQUEST_FILES_ORG_QUOTA)" == 50Gi && "$(envv request-files INFRARED_REQUEST_FILES_KEEP_DAYS)" == 7 ]]; then
  ok "api.requestFiles sets the API's quota and days"
else bad "api.requestFiles did not reach the API"; fi
if helm template infrared "$chart" -n infrared --set api.requestFiles.orgQuota=lots >/dev/null 2>&1; then
  bad "the schema takes a request-files quota that is no quantity"
else ok "the schema refuses a request-files quota that is no quantity"; fi

step "the network fence (tenancy.networkPolicies, ADR 0066 D1)"
# Off by default: no NetworkPolicy, nothing handed to the operator. On: the
# operator fences every org's namespaces, and this chart its own namespace.
helm template infrared "$chart" -n infrared --set tenancy.networkPolicies.enabled=true >"$out/network-policies.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" --set tenancy.networkPolicies.enabled=true \
  >"$out/network-policies-gitea.yaml"
if helm lint --strict "$chart" "${install[@]}" "${gitea[@]}" --set tenancy.networkPolicies.enabled=true >"$out/lint.log" 2>&1; then
  ok "lint install with Gitea and the network fence"
else cat "$out/lint.log"; bad "lint install with Gitea and the network fence"; fi
check defaults.yaml "no NetworkPolicy by default" '^kind: NetworkPolicy$' 0
check defaults.yaml "the network fence handed to nobody by default" 'INFRARED_NETWORK_POLICIES' 0
check network-policies.yaml "three NetworkPolicies with the fence on" '^kind: NetworkPolicy$' 3
if [[ "$(envv network-policies INFRARED_NETWORK_POLICIES)" == true ]]; then ok "the fence handed to the operator (INFRARED_NETWORK_POLICIES)"
else bad "INFRARED_NETWORK_POLICIES is '$(envv network-policies INFRARED_NETWORK_POLICIES)', want true"; fi
np() { yq -N -o json -I0 "select(.kind == \"NetworkPolicy\" and .metadata.name == \"$2\") | .spec" "$out/$1.yaml"; }
platform_peer='{"from":[{"namespaceSelector":{"matchExpressions":[{"key":"infrared.darkshift.io/org","operator":"DoesNotExist"},{"key":"infrared.darkshift.io/zone","operator":"DoesNotExist"}]}}]}'
fence="$(np network-policies infrared-fence)"
if [[ "$(yq -p json -o json -I0 '.podSelector' <<<"$fence")" == '{"matchExpressions":[{"key":"app.kubernetes.io/component","operator":"NotIn","values":["api"]}]}' ]] \
  && [[ "$(yq -p json -o json -I0 '.ingress[0]' <<<"$fence")" == "$platform_peer" ]] \
  && [[ "$(yq -p json -o json -I0 '[.ingress[1].ports[].port, .ingress[2].ports[].port]' <<<"$fence")" == '[3000,8081]' ]] \
  && [[ "$(yq -p json -o json -I0 '[.ingress[1].from[0].namespaceSelector, .ingress[2].from[0].podSelector.matchLabels]' <<<"$fence")" \
    == '[{"matchLabels":{"app.kubernetes.io/managed-by":"infrared"},"matchExpressions":[{"key":"infrared.darkshift.io/org","operator":"Exists"}]},{"infrared.darkshift.io/mcp":"true"}]' ]]; then
  ok "every pod but the API admits the platform alone, Gitea the org's steps and builds, and MCP's code listener the steps that may use it"
else bad "infrared-fence is wrong: $fence"; fi
api="$(np network-policies infrared-api)"
# The API's callers, by rule: what each admits, as namespace/pod and port.
callers="$(yq -p json -o json -I0 '[.ingress[] | ([.from[] | ((.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]) // "infrared") + "/" + ((.podSelector.matchLabels["app.kubernetes.io/component"]) // (.podSelector.matchLabels["app.kubernetes.io/name"]) // (.podSelector.matchLabels["gateway.envoyproxy.io/owning-gateway-name"]) // (.podSelector.matchLabels.app) // (.podSelector.matchExpressions[0].values | join("+")))] | join(",")) + "@" + ([.ports[].port | tostring] | join(","))]' <<<"$api")"
if [[ "$callers" == '["infrared/ui,infrared/mcp,infrared/operator,infrared/summary-video@8080","infrared/@8080","ate-system/atenet-egress@8080","envoy-gateway-system/edge,kube-system/traefik@8080","monitoring/vmalertmanager+grafana@8080","monitoring/vmagent@9090"]' ]] \
  && [[ "$(yq -p json -o json -I0 '.podSelector.matchLabels["app.kubernetes.io/component"]' <<<"$api")" == '"api"' ]]; then
  ok "the API admits the UI, MCP, the operator, the summary videos, the steps with request files (as runner pods or through atenet-egress), the edge, Alertmanager, Grafana and vmagent alone (ADR 0066 D2)"
else bad "infrared-api's callers are $callers"; fi
# A step of a Change whose request carries files (ADR 0103): an org's runner pod
# the operator labels, and only one of a run, fetches them from the API.
if [[ "$(yq -p json -o json -I0 '.ingress[1].from' <<<"$api")" \
    == '[{"namespaceSelector":{"matchLabels":{"app.kubernetes.io/managed-by":"infrared"},"matchExpressions":[{"key":"infrared.darkshift.io/org","operator":"Exists"}]},"podSelector":{"matchLabels":{"infrared.darkshift.io/request-files":"true"},"matchExpressions":[{"key":"infrared.darkshift.io/run","operator":"Exists"}]}}]' ]]; then
  ok "the API admits an org's runner pods that fetch request files (ADR 0103), and no other org pod"
else bad "infrared-api's request-files rule is $(yq -p json -o json -I0 '.ingress[1]' <<<"$api")"; fi
# The same fetch from a step on Agent Substrate actors leaves through
# atenet-egress, which applies each actor's EgressPolicy (operator e77e825).
if [[ "$(yq -p json -o json -I0 '.ingress[2].from' <<<"$api")" \
    == '[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"ate-system"}},"podSelector":{"matchLabels":{"app":"atenet-egress"}}}]' ]]; then
  ok "the API admits Agent Substrate's atenet-egress, the way out of actors that fetch request files"
else bad "infrared-api's actors rule is $(yq -p json -o json -I0 '.ingress[2]' <<<"$api")"; fi
snap="$(np network-policies infrared-zone-snapshot)"
if [[ "$(yq -p json -o json -I0 '[.policyTypes[], (.egress | length | tostring), .egress[1].to[0].namespaceSelector.matchExpressions[0].key, .egress[2].to[0].ipBlock.cidr]' <<<"$snap")" \
    == '["Egress","3","infrared.darkshift.io/zone","0.0.0.0/0"]' ]]; then
  ok "a zone snapshot reaches DNS, the zones and the internet outside the private ranges alone"
else bad "infrared-zone-snapshot is wrong: $snap"; fi
check network-policies-gitea.yaml "Gitea's install keeps the three policies" '^kind: NetworkPolicy$' 3

step "the registry by identity and the stores' own security (tenancy.registryPulls, tenancy.storesSecurity, ADR 0066 D3)"
# Off by default: nothing handed to the operator. On: one variable each, and no
# object of their own: the operator writes each zone's zot-pull, and the gitops
# template closes the registry's reads and secures SeaweedFS.
helm template infrared "$chart" -n infrared --include-crds --set tenancy.registryPulls.enabled=true --set tenancy.storesSecurity.enabled=true \
  >"$out/registry-pulls.yaml"
if helm lint --strict "$chart" "${install[@]}" --set tenancy.registryPulls.enabled=true --set tenancy.storesSecurity.enabled=true \
  >"$out/lint.log" 2>&1; then
  ok "lint install with the registry by identity and the stores' own security"
else cat "$out/lint.log"; bad "lint install with the registry by identity and the stores' own security"; fi
check defaults.yaml "the registry by identity handed to nobody by default" 'INFRARED_REGISTRY_PULLS' 0
check defaults.yaml "the stores' own security handed to nobody by default" 'INFRARED_STORES_SECURITY' 0
if [[ "$(envv registry-pulls INFRARED_REGISTRY_PULLS)" == true ]] && [[ "$(envv registry-pulls INFRARED_STORES_SECURITY)" == true ]]; then
  ok "both handed to the operator (INFRARED_REGISTRY_PULLS, INFRARED_STORES_SECURITY)"
else bad "INFRARED_REGISTRY_PULLS is '$(envv registry-pulls INFRARED_REGISTRY_PULLS)', INFRARED_STORES_SECURITY '$(envv registry-pulls INFRARED_STORES_SECURITY)', want true"; fi
objects() { yq -N -r 'select(.kind != null) | .kind + "/" + (.metadata.namespace // "") + "/" + .metadata.name' "$out/$1.yaml" | sort; }
if [[ "$(objects registry-pulls)" == "$(objects defaults)" ]]; then ok "neither renders an object of its own"
else bad "the switches render objects of their own: $(diff <(objects defaults) <(objects registry-pulls) | tr '\n' ' ')"; fi
for key in tenancy.registryPulls.enable tenancy.storesSecurity.on; do
  if helm template infrared "$chart" -n infrared --set "$key=true" >/dev/null 2>&1; then bad "the schema took $key"
  else ok "the schema refuses $key"; fi
done

step "agent steps' permissions, runners' egress by name and the management cluster's egress (runner.permissions, runner.networkPolicy.egressByName, managementCluster.egressAddresses; ADR 0066 D7, workspace TODO 52 and 461)"
# Off by default: nothing handed to the operator. On: one variable each, exact,
# and no object of their own: the operator writes the runners' FQDN network
# policies and sets each step's runner itself.
helm template infrared "$chart" -n infrared --include-crds --set runner.permissions=strict \
  --set runner.networkPolicy.egressByName.enabled=true --set 'managementCluster.egressAddresses={34.1.2.3,34.1.2.0/28}' \
  >"$out/agent-reach.yaml"
if helm lint --strict "$chart" "${install[@]}" --set runner.permissions=strict --set runner.networkPolicy.egressByName.enabled=true \
  --set 'managementCluster.egressAddresses={34.1.2.3}' >"$out/lint.log" 2>&1; then
  ok "lint install with strict permissions, egress by name and the management cluster's egress"
else cat "$out/lint.log"; bad "lint install with strict permissions, egress by name and the management cluster's egress"; fi
for v in INFRARED_RUNNER_PERMISSIONS INFRARED_RUNNER_EGRESS INFRARED_MANAGEMENT_EGRESS; do
  check defaults.yaml "$v handed to nobody by default" "name: $v\$" 0
done
opvar() { yq -r "select(.kind == \"Deployment\" and .metadata.name == \"infrared-operator\") | .spec.template.spec.containers[0].env[] | select(.name == \"$2\") | .value" "$out/$1.yaml"; }
if [[ "$(opvar agent-reach INFRARED_RUNNER_PERMISSIONS)" == strict ]]; then ok "strict handed to the operator (INFRARED_RUNNER_PERMISSIONS)"
else bad "INFRARED_RUNNER_PERMISSIONS is '$(opvar agent-reach INFRARED_RUNNER_PERMISSIONS)', want strict"; fi
want_egress='{"hosts":["proxy.golang.org","sum.golang.org","registry.npmjs.org","pypi.org","files.pythonhosted.org"]}'
if [[ "$(opvar agent-reach INFRARED_RUNNER_EGRESS)" == "$want_egress" ]]; then ok "the default hosts handed to the operator as JSON (INFRARED_RUNNER_EGRESS)"
else bad "INFRARED_RUNNER_EGRESS is '$(opvar agent-reach INFRARED_RUNNER_EGRESS)', want $want_egress"; fi
if [[ "$(opvar agent-reach INFRARED_MANAGEMENT_EGRESS)" == "34.1.2.3,34.1.2.0/28" ]]; then ok "the egress addresses handed to the operator (INFRARED_MANAGEMENT_EGRESS)"
else bad "INFRARED_MANAGEMENT_EGRESS is '$(opvar agent-reach INFRARED_MANAGEMENT_EGRESS)', want 34.1.2.3,34.1.2.0/28"; fi
if [[ "$(objects agent-reach)" == "$(objects defaults)" ]]; then ok "none renders an object of its own"
else bad "the values render objects of their own: $(diff <(objects defaults) <(objects agent-reach) | tr '\n' ' ')"; fi
if helm template infrared "$chart" -n infrared --set runner.networkPolicy.egressByName.enabled=true --set runner.networkPolicy.enabled=false \
  >"$out/egress-no-policy.log" 2>&1; then bad "egress by name rendered without the runner NetworkPolicy"
elif grep -q 'egressByName needs runner.networkPolicy.enabled' "$out/egress-no-policy.log"; then ok "egress by name refuses to render without the runner NetworkPolicy"
else cat "$out/egress-no-policy.log"; bad "egress by name failed for another reason without the runner NetworkPolicy"; fi
for set in runner.permissions=open 'runner.networkPolicy.egressByName.hosts={10.74.0.50}' \
  'runner.networkPolicy.egressByName.hosts={https://proxy.golang.org}' 'managementCluster.egressAddresses={stores}' \
  runner.networkPolicy.egressByName.host=proxy.golang.org; do
  if helm template infrared "$chart" -n infrared --set "$set" >/dev/null 2>&1; then bad "the schema took $set"
  else ok "the schema refuses $set"; fi
done
check defaults.yaml "the operator may write runners' FQDN network policies (generated RBAC)" 'fqdnnetworkpolicies' 1

step "each agent step's own keys for its agent and e2e hosts (runner.stepSecret.required; the security review of 2026-11-21, F27; the Fix plan's C19, second half)"
# Off by default: nothing handed to the operator, which then gives no step a key,
# and the hosts serve their first caller, as before. On: one variable, on the
# operator alone, and no object of its own: the operator writes each runner Job's
# Secret <run>-<step>-hosts in the org's namespace itself.
helm template infrared "$chart" -n infrared --include-crds --set runner.stepSecret.required=true >"$out/step-secret.yaml"
if helm lint --strict "$chart" "${install[@]}" --set runner.stepSecret.required=true >"$out/lint.log" 2>&1; then
  ok "lint install with each step's own host keys"
else cat "$out/lint.log"; bad "lint install with each step's own host keys"; fi
for f in defaults install ghcr ghcr-adopted gitea code-index actors; do
  check "$f.yaml" "$f: no step gets host keys by default (no INFRARED_STEP_SECRET_REQUIRED)" 'INFRARED_STEP_SECRET_REQUIRED' 0
done
if [[ "$(opvar step-secret INFRARED_STEP_SECRET_REQUIRED)" == true ]]; then ok "true handed to the operator (INFRARED_STEP_SECRET_REQUIRED)"
else bad "INFRARED_STEP_SECRET_REQUIRED is '$(opvar step-secret INFRARED_STEP_SECRET_REQUIRED)', want true"; fi
check step-secret.yaml "INFRARED_STEP_SECRET_REQUIRED on the operator alone" 'name: INFRARED_STEP_SECRET_REQUIRED$' 1
if [[ "$(objects step-secret)" == "$(objects defaults)" ]]; then ok "it renders no object of its own: the operator writes each step's keys"
else bad "runner.stepSecret.required renders objects of its own: $(diff <(objects defaults) <(objects step-secret) | tr '\n' ' ')"; fi
check step-secret.yaml "no template renders a step's host keys" '^  name: .*-hosts$' 0
for set in runner.stepSecret.enabled=true runner.stepSecret=true; do
  if helm template infrared "$chart" -n infrared --set "$set" >/dev/null 2>&1; then bad "the schema took $set"
  else ok "the schema refuses $set"; fi
done
if helm template infrared "$chart" -n infrared --set-string runner.stepSecret.required=yes >/dev/null 2>&1; then
  bad "the schema took runner.stepSecret.required as a string"
else ok "the schema refuses runner.stepSecret.required as a string"; fi

step "the rest of the tenancy (tenancy.tenantPods, quotas, admissionPolicies, denyLogging, argoCD; ADR 0066 D4, D5, D6, D10)"
# Off by default: nothing handed to the operator. On: one variable each,
# tenants' pods and quotas as the JSON the operator reads, and no object of
# their own: the operator writes the zones' blocks, the quotas and the
# admission policies, and the gitops template carries the five.
tenancy_on=(--set tenancy.tenantPods.enabled=true
  --set-json 'tenancy.tenantPods.placement={"nodeSelector":{"infrared.darkshift.io/pool":"tenants"},"tolerations":[{"key":"infrared.darkshift.io/tenants","operator":"Equal","value":"true","effect":"NoSchedule"}],"runtimeClassName":"gvisor"}'
  --set tenancy.quotas.enabled=true --set tenancy.admissionPolicies.enabled=true
  --set tenancy.denyLogging.enabled=true --set tenancy.argoCD.restrictDefaultProject=true
  --set tenancy.argoCD.orgClusterMemory=4Gi --set tenancy.remoteClusters.enabled=true)
helm template infrared "$chart" -n infrared --include-crds "${tenancy_on[@]}" >"$out/tenancy.yaml"
if helm lint --strict "$chart" "${install[@]}" "${tenancy_on[@]}" >"$out/lint.log" 2>&1; then
  ok "lint install with the rest of the tenancy"
else cat "$out/lint.log"; bad "lint install with the rest of the tenancy"; fi
for v in INFRARED_TENANT_PODS INFRARED_TENANT_QUOTAS INFRARED_ADMISSION_POLICIES INFRARED_ADMISSION_PLATFORM_NAMESPACES INFRARED_DENY_LOGGING INFRARED_ARGOCD_RESTRICT_DEFAULT_PROJECT INFRARED_ARGOCD_ORG_CLUSTER_MEMORY INFRARED_TENANT_REMOTE_CLUSTERS; do
  check defaults.yaml "$v handed to nobody by default" "$v" 0
done
# The install's own platform namespaces, which Argo CD may make while the
# admission policies are on (the security review of 2026-11-21, F31): handed
# on as JSON with the policies, and to nobody without them or when empty.
check tenancy.yaml "no platform namespaces of the install's own handed on when none is listed" INFRARED_ADMISSION_PLATFORM_NAMESPACES 0
helm template infrared "$chart" -n infrared --set tenancy.admissionPolicies.enabled=true \
  --set-json 'tenancy.admissionPolicies.platformNamespaces=["private-access","chatwoot"]' >"$out/admission-namespaces.yaml"
helm template infrared "$chart" -n infrared \
  --set-json 'tenancy.admissionPolicies.platformNamespaces=["private-access"]' >"$out/admission-namespaces-off.yaml"
# openv <render> <name>: the operator's variable, as the operator reads it.
openv() {
  yq -N -r "select(.kind == \"Deployment\" and .metadata.name == \"infrared-operator\") | .spec.template.spec.containers[]
    | select(.name == \"operator\") | .env[] | select(.name == \"$2\") | .value" "$out/$1.yaml"
}
want_pods='{"placement":{"nodeSelector":{"infrared.darkshift.io/pool":"tenants"},"runtimeClassName":"gvisor","tolerations":[{"effect":"NoSchedule","key":"infrared.darkshift.io/tenants","operator":"Equal","value":"true"}]}}'
want_quotas='{"builds":{"concurrency":2,"memory":"4Gi"},"zones":{"cpu":"2","memory":"4Gi","pods":20,"storage":"10Gi","volumes":4}}'
if [[ "$(openv tenancy INFRARED_TENANT_PODS)" == "$want_pods" ]] && [[ "$(openv tenancy INFRARED_TENANT_QUOTAS)" == "$want_quotas" ]]; then
  ok "tenants' pods and quotas handed to the operator as the JSON it reads"
else bad "INFRARED_TENANT_PODS is '$(openv tenancy INFRARED_TENANT_PODS)', INFRARED_TENANT_QUOTAS '$(openv tenancy INFRARED_TENANT_QUOTAS)'"; fi
if [[ "$(openv admission-namespaces INFRARED_ADMISSION_PLATFORM_NAMESPACES)" == '["private-access","chatwoot"]' ]] \
  && [[ -z "$(openv admission-namespaces-off INFRARED_ADMISSION_PLATFORM_NAMESPACES)" ]]; then
  ok "the install's own platform namespaces handed on as JSON with the admission policies alone"
else bad "INFRARED_ADMISSION_PLATFORM_NAMESPACES is '$(openv admission-namespaces INFRARED_ADMISSION_PLATFORM_NAMESPACES)' with the policies, '$(openv admission-namespaces-off INFRARED_ADMISSION_PLATFORM_NAMESPACES)' without"; fi
switches="$(openv tenancy INFRARED_ADMISSION_POLICIES),$(openv tenancy INFRARED_DENY_LOGGING),$(openv tenancy INFRARED_ARGOCD_RESTRICT_DEFAULT_PROJECT),$(openv tenancy INFRARED_TENANT_REMOTE_CLUSTERS)"
if [[ "$switches" == true,true,true,true ]]; then
  ok "the admission policies, deny logging, Argo CD's default project and the tenancy on workload clusters handed to the operator"
else bad "INFRARED_ADMISSION_POLICIES, INFRARED_DENY_LOGGING, INFRARED_ARGOCD_RESTRICT_DEFAULT_PROJECT, INFRARED_TENANT_REMOTE_CLUSTERS are $switches"; fi
if [[ "$(openv tenancy INFRARED_ARGOCD_ORG_CLUSTER_MEMORY)" == 4Gi ]]; then
  ok "the memory of Argo CD's two controllers handed to the operator"
else bad "INFRARED_ARGOCD_ORG_CLUSTER_MEMORY is '$(openv tenancy INFRARED_ARGOCD_ORG_CLUSTER_MEMORY)'"; fi
helm template infrared "$chart" -n infrared --set tenancy.tenantPods.enabled=true --set tenancy.quotas.enabled=true \
  --set tenancy.quotas.zones.cpu=500m >"$out/tenancy-bare.yaml"
if [[ "$(openv tenancy-bare INFRARED_TENANT_PODS)" == '{"placement":{}}' ]] \
  && [[ "$(openv tenancy-bare INFRARED_TENANT_QUOTAS)" == '{"builds":{"concurrency":2,"memory":"4Gi"},"zones":{"cpu":"500m","memory":"4Gi","pods":20,"storage":"10Gi","volumes":4}}' ]]; then
  ok "tenants' pods without a placement hand on an empty one, and a quota changed alone keeps the other defaults"
else bad "INFRARED_TENANT_PODS is '$(openv tenancy-bare INFRARED_TENANT_PODS)', INFRARED_TENANT_QUOTAS '$(openv tenancy-bare INFRARED_TENANT_QUOTAS)'"; fi
if [[ "$(objects tenancy)" == "$(objects defaults)" ]]; then ok "none renders an object of its own"
else bad "the tenancy renders objects of its own: $(diff <(objects defaults) <(objects tenancy) | tr '\n' ' ')"; fi
for key in tenancy.tenantPods.placement.resources.limits.memory=1Gi tenancy.quotas.zones.gpus=1 tenancy.quotas.builds.concurrency=0 \
  tenancy.admissionPolicies.on=true tenancy.argoCD.restrictDefault=true tenancy.argoCD.orgClusterMemory=true \
  tenancy.argoCD.orgClusterMemory=512Mi tenancy.tenantPods.placement.runtimeClassName=Not_A_Name \
  'tenancy.admissionPolicies.platformNamespaces={Not_A_Namespace}'; do
  if helm template infrared "$chart" -n infrared --set "$key" >/dev/null 2>&1; then bad "the schema took $key"
  else ok "the schema refuses $key"; fi
done
# The videos' placement reaches the operator as the JSON it reads, and by
# default, or with videos off, the operator is told nothing new.
if [[ "$(openv video-placement INFRARED_SUMMARY_VIDEO_PLACEMENT)" == '{"nodeSelector":{"darkshift.io/pool":"agents"},"resources":{"requests":{"cpu":"1"}},"tolerations":[{"effect":"NoSchedule","key":"darkshift.io/pool","operator":"Equal","value":"ci"}]}' ]] \
  && ! grep -q INFRARED_SUMMARY_VIDEO_PLACEMENT "$out/defaults.yaml" "$out/video-placement-no-videos.yaml"; then
  ok "summaryvideo.placement reaches the operator as JSON, and is absent by default and without videos"
else bad "INFRARED_SUMMARY_VIDEO_PLACEMENT is '$(openv video-placement INFRARED_SUMMARY_VIDEO_PLACEMENT)', or it is there by default or without videos"; fi
if helm template infrared "$chart" -n infrared --set summaryvideo.placement.runtimeClassName=Not_A_Name >/dev/null 2>&1; then
  bad "summaryvideo.placement.runtimeClassName=Not_A_Name rendered"
else ok "the schema refuses a videos' placement whose runtime class is no name"; fi
# A placement's runtime class (ADR 0066 D5) reaches builds and steps; left
# out, their placements are what they were.
helm template infrared "$chart" -n infrared --set builds.placement.runtimeClassName=gvisor --set runner.placement.runtimeClassName=gvisor \
  >"$out/runtime-class.yaml"
if [[ "$(openv runtime-class INFRARED_BUILD_PLACEMENT)" == '{"nodeSelector":{},"resources":{},"runtimeClassName":"gvisor","tolerations":[]}' ]] \
  && [[ "$(openv runtime-class INFRARED_AGENT_STEP_PLACEMENT)" == '{"nodeSelector":{},"resources":{},"runtimeClassName":"gvisor","tolerations":[]}' ]] \
  && [[ "$(openv defaults INFRARED_BUILD_PLACEMENT)" == '{"nodeSelector":{},"resources":{},"tolerations":[]}' ]]; then
  ok "runtimeClassName reaches the builds' and the steps' placements, and is absent by default"
else bad "INFRARED_BUILD_PLACEMENT is '$(openv runtime-class INFRARED_BUILD_PLACEMENT)', INFRARED_AGENT_STEP_PLACEMENT '$(openv runtime-class INFRARED_AGENT_STEP_PLACEMENT)', by default '$(openv defaults INFRARED_BUILD_PLACEMENT)'"; fi
# Agent steps' runner Jobs in a sandbox (runner.sandbox): the RuntimeClass and
# its nodes reach the operator as the JSON it reads, the steps' placement as it
# was; nothing by default, nor with an empty class; nodes alone are refused.
helm template infrared "$chart" -n infrared --set runner.sandbox.runtimeClassName=gvisor \
  --set-json 'runner.sandbox.nodeSelector={"darkshift.io/pool":"sandbox"}' \
  --set-json 'runner.sandbox.tolerations=[{"key":"darkshift.io/pool","operator":"Equal","value":"sandbox","effect":"NoSchedule"}]' \
  --set-json 'runner.placement.nodeSelector={"darkshift.io/pool":"agents"}' >"$out/runner-sandbox.yaml"
helm template infrared "$chart" -n infrared --set runner.sandbox.runtimeClassName=gvisor >"$out/runner-sandbox-class.yaml"
want_sandbox='{"nodeSelector":{"darkshift.io/pool":"sandbox"},"runtimeClassName":"gvisor","tolerations":[{"effect":"NoSchedule","key":"darkshift.io/pool","operator":"Equal","value":"sandbox"}]}'
if [[ "$(openv runner-sandbox INFRARED_RUNNER_SANDBOX)" == "$want_sandbox" ]] \
  && [[ "$(openv runner-sandbox INFRARED_AGENT_STEP_PLACEMENT)" == '{"nodeSelector":{"darkshift.io/pool":"agents"},"resources":{},"tolerations":[]}' ]] \
  && [[ "$(openv runner-sandbox-class INFRARED_RUNNER_SANDBOX)" == '{"nodeSelector":{},"runtimeClassName":"gvisor","tolerations":[]}' ]] \
  && [[ -z "$(openv defaults INFRARED_RUNNER_SANDBOX)" ]]; then
  ok "runner.sandbox reaches the operator as JSON beside the steps' placement, and is absent by default"
else bad "INFRARED_RUNNER_SANDBOX is '$(openv runner-sandbox INFRARED_RUNNER_SANDBOX)', the class alone '$(openv runner-sandbox-class INFRARED_RUNNER_SANDBOX)', by default '$(openv defaults INFRARED_RUNNER_SANDBOX)'"; fi
check defaults.yaml "runner.sandbox off: no INFRARED_RUNNER_SANDBOX" '^            - name: INFRARED_RUNNER_SANDBOX$' 0
refuse "runner.sandbox's nodes without its RuntimeClass are refused" "need runner.sandbox.runtimeClassName" \
  --set-json 'runner.sandbox.nodeSelector={"darkshift.io/pool":"sandbox"}'
for key in runner.sandbox.runtimeClassName=G_Visor runner.sandbox.resources.limits.memory=6Gi; do
  if helm template infrared "$chart" -n infrared --set "$key" >/dev/null 2>&1; then bad "the schema took $key"
  else ok "the schema refuses $key"; fi
done
# A role's own image (runner.roleImages, infrared-docs-internal ADR 0127, decision
# 7): the list reaches the operator comma-joined, and the ValidatingAdmissionPolicy
# that refuses any other image renders with it, bound to deny. Neither renders by
# default: the gitops template's infrared AppProject allows neither kind until an
# install that lists an image allows them. The schema takes whole references
# pinned by digest, each once.
hex64=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
role_a="registry.example/infrared-runner-agent:v1@sha256:$hex64"
role_b="registry.example/code-audit@sha256:$hex64"
helm template infrared "$chart" -n infrared --set-json "runner.roleImages=[\"$role_a\",\"$role_b\"]" >"$out/role-images.yaml"
role_policy="$(yq -N -r 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "infrared-agentrole-images")
  | .spec.validations[0].expression' "$out/role-images.yaml")"
role_binding="$(yq -N -r 'select(.kind == "ValidatingAdmissionPolicyBinding" and .metadata.name == "infrared-agentrole-images")
  | .spec.policyName + " " + (.spec.validationActions | join(","))' "$out/role-images.yaml")"
if [[ "$(openv role-images INFRARED_ROLE_IMAGES)" == "$role_a,$role_b" ]] \
  && [[ "$role_policy" == *"object.spec.image in [\"$role_a\",\"$role_b\"]" ]] \
  && [[ "$role_binding" == "infrared-agentrole-images Deny" ]] \
  && [[ -z "$(openv defaults INFRARED_ROLE_IMAGES)" ]] \
  && [[ -z "$(yq -N -r 'select(.kind == "ValidatingAdmissionPolicy" or .kind == "ValidatingAdmissionPolicyBinding") | .metadata.name' "$out/defaults.yaml")" ]]; then
  ok "runner.roleImages reaches the operator and an admission policy bound to deny, and neither renders by default"
else bad "INFRARED_ROLE_IMAGES is '$(openv role-images INFRARED_ROLE_IMAGES)', by default '$(openv defaults INFRARED_ROLE_IMAGES)'; the policy's expression '$role_policy'; its binding '$role_binding'"; fi
for v in '["registry.example/agent:latest"]' "[\"registry.example/agent@sha256:0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef\"]" \
  "[\"$role_a\",\"$role_a\"]" "\"$role_a\"" "[\"$role_a \"]"; do
  if helm template infrared "$chart" -n infrared --set-json "runner.roleImages=$v" >/dev/null 2>&1; then bad "the schema took runner.roleImages=$v"
  else ok "the schema refuses runner.roleImages=$v"; fi
done
# The code audit role (runner.codeAudit, codeAudit.image; ADR 0127): on, its image
# reaches the operator as INFRARED_CATALOG_ROLE_IMAGES and joins the role images
# the operator and the admission policy allow, after runner.roleImages' own; on
# without a digest, the render fails; off, as by default, none of it renders.
helm template infrared "$chart" -n infrared --set runner.codeAudit=true --set codeAudit.image.tag=v9 \
  --set "codeAudit.image.digest=sha256:$hex64" --set-json "runner.roleImages=[\"$role_a\"]" >"$out/code-audit.yaml"
audit_image="$(yq -N -r '.codeAudit.image.repository' "$chart/values.yaml"):v9@sha256:$hex64"
audit_policy="$(yq -N -r 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "infrared-agentrole-images")
  | .spec.validations[0].expression' "$out/code-audit.yaml")"
if [[ "$(openv code-audit INFRARED_CATALOG_ROLE_IMAGES)" == code-audit=*"/$audit_image" ]] \
  && [[ "$(openv code-audit INFRARED_ROLE_IMAGES)" == "$role_a,"*"/$audit_image" ]] \
  && [[ "$audit_policy" == *"object.spec.image in [\"$role_a\",\""*"/$audit_image\"]" ]] \
  && [[ -z "$(openv defaults INFRARED_CATALOG_ROLE_IMAGES)" ]]; then
  ok "runner.codeAudit gives the operator the code audit's image, and the operator and the admission policy allow it; off renders neither"
else bad "INFRARED_CATALOG_ROLE_IMAGES is '$(openv code-audit INFRARED_CATALOG_ROLE_IMAGES)', by default '$(openv defaults INFRARED_CATALOG_ROLE_IMAGES)'; INFRARED_ROLE_IMAGES '$(openv code-audit INFRARED_ROLE_IMAGES)'; the policy's expression '$audit_policy'"; fi
if helm template infrared "$chart" -n infrared --set runner.codeAudit=true >/dev/null 2>"$out/code-audit-nodigest.err"; then
  bad "runner.codeAudit rendered without codeAudit.image.digest"
elif grep -q 'codeAudit.image.digest is empty' "$out/code-audit-nodigest.err"; then ok "runner.codeAudit refuses to render without codeAudit.image.digest"
else bad "runner.codeAudit without a digest failed for another reason: $(head -c 300 "$out/code-audit-nodigest.err")"; fi
for key in runner.codeAudit=yes codeAudit.image.tagg=v1; do
  if helm template infrared "$chart" -n infrared --set "$key" >/dev/null 2>&1; then bad "the schema took $key"
  else ok "the schema refuses $key"; fi
done
# Tenant orgs' builds on a workload cluster (builds.cluster, ADR 0104 D4): both
# values reach the operator; neither renders by default; the registry alone is refused.
helm template infrared "$chart" -n infrared --set builds.cluster=google-zone-saas-v1 --set builds.clusterRegistry=10.108.0.50:5000 \
  >"$out/builds-cluster.yaml"
if [[ "$(openv builds-cluster INFRARED_BUILDS_CLUSTER)" == google-zone-saas-v1 ]] && [[ "$(openv builds-cluster INFRARED_BUILDS_REGISTRY)" == 10.108.0.50:5000 ]] \
  && [[ -z "$(openv defaults INFRARED_BUILDS_CLUSTER)" ]] && [[ -z "$(openv defaults INFRARED_BUILDS_REGISTRY)" ]]; then
  ok "builds.cluster and builds.clusterRegistry reach the operator, and are absent by default"
else bad "INFRARED_BUILDS_CLUSTER is '$(openv builds-cluster INFRARED_BUILDS_CLUSTER)', INFRARED_BUILDS_REGISTRY '$(openv builds-cluster INFRARED_BUILDS_REGISTRY)', by default '$(openv defaults INFRARED_BUILDS_CLUSTER)'"; fi
for key in builds.clusterRegistry=10.108.0.50:5000 builds.cluster=Not_A_Cluster builds.clusterRegistry=http://10.108.0.50:5000; do
  if helm template infrared "$chart" -n infrared --set "$key" >/dev/null 2>&1; then bad "the chart took $key"
  else ok "the chart refuses $key"; fi
done
rules_on() { yq -N -o json -I0 "select(.kind == \"ClusterRole\" and .metadata.name == \"infrared-operator\") | [.rules[] | select(.apiGroups[] == \"$2\") | .resources[]] | unique" "$out/$1.yaml"; }
if [[ "$(rules_on defaults admissionregistration.k8s.io)" == *validatingadmissionpolicies* ]] && [[ "$(rules_on defaults networking.gke.io)" == *networkloggings* ]] \
  && [[ "$(rules_on defaults '')" == *resourcequotas* ]]; then
  ok "the operator may keep the policies, GKE's NetworkLogging and the quotas"
else bad "the operator's ClusterRole lacks the tenancy's rules: $(rules_on defaults admissionregistration.k8s.io) $(rules_on defaults networking.gke.io)"; fi

step "the default cluster (tenancy.defaultCluster; ADR 0104 D5, workspace TODO 958)"
# Empty by default: nothing handed to the operator. Set: one variable, its name,
# and no object of its own.
helm template infrared "$chart" -n infrared --include-crds --set tenancy.defaultCluster=google-zone-saas-v1 >"$out/default-cluster.yaml"
check defaults.yaml "INFRARED_DEFAULT_CLUSTER handed to nobody by default" "name: INFRARED_DEFAULT_CLUSTER$" 0
if [[ "$(openv default-cluster INFRARED_DEFAULT_CLUSTER)" == "google-zone-saas-v1" ]]; then
  ok "the default cluster handed to the operator by name"
else bad "INFRARED_DEFAULT_CLUSTER is '$(openv default-cluster INFRARED_DEFAULT_CLUSTER)'"; fi
if [[ "$(objects default-cluster)" == "$(objects defaults)" ]]; then ok "the default cluster renders no object of its own"
else bad "the default cluster renders objects of its own: $(diff <(objects defaults) <(objects default-cluster) | tr '\n' ' ')"; fi

step "the caps (tenancy.buildCaps, tenancy.tenantStorage; workspace TODO 473)"
# Off by default: nothing handed to the operator. On: one variable each, as
# the JSON the operator reads, and no object of their own: the operator
# writes the tallies, the pause quotas and the storage policy, and the gitops
# template carries both.
caps_on=(--set tenancy.buildCaps.enabled=true --set tenancy.tenantStorage.enabled=true --set tenancy.tenantStorage.capGi=400)
helm template infrared "$chart" -n infrared --include-crds "${caps_on[@]}" >"$out/caps.yaml"
if helm lint --strict "$chart" "${install[@]}" "${caps_on[@]}" >"$out/lint.log" 2>&1; then
  ok "lint install with the caps"
else cat "$out/lint.log"; bad "lint install with the caps"; fi
for v in INFRARED_BUILD_CAPS INFRARED_TENANT_STORAGE; do
  check defaults.yaml "$v handed to nobody by default" "$v" 0
done
if [[ "$(openv caps INFRARED_BUILD_CAPS)" == '{"deadlineMinutes":20,"minutesPerOrgPerDay":60}' ]] \
  && [[ "$(openv caps INFRARED_TENANT_STORAGE)" == '{"capGi":400,"minDiskGi":10}' ]]; then
  ok "the build caps and the tenants' storage handed to the operator as the JSON it reads"
else bad "INFRARED_BUILD_CAPS is '$(openv caps INFRARED_BUILD_CAPS)', INFRARED_TENANT_STORAGE '$(openv caps INFRARED_TENANT_STORAGE)'"; fi
helm template infrared "$chart" -n infrared --set tenancy.buildCaps.enabled=true --set tenancy.buildCaps.deadlineMinutes=0 >"$out/caps-minutes.yaml"
if [[ "$(openv caps-minutes INFRARED_BUILD_CAPS)" == '{"deadlineMinutes":0,"minutesPerOrgPerDay":60}' ]]; then
  ok "the build minutes alone, with no deadline"
else bad "INFRARED_BUILD_CAPS is '$(openv caps-minutes INFRARED_BUILD_CAPS)'"; fi
if [[ "$(objects caps)" == "$(objects defaults)" ]]; then ok "neither renders an object of its own"
else bad "the caps render objects of their own: $(diff <(objects defaults) <(objects caps) | tr '\n' ' ')"; fi
# The operator refuses to start on a cap it cannot keep, so the schema
# refuses it first: both caps zero, no storage to share, a key the operator
# does not read, or minutes that are not whole.
for keys in "tenancy.buildCaps.enabled=true,tenancy.buildCaps.deadlineMinutes=0,tenancy.buildCaps.minutesPerOrgPerDay=0" \
  "tenancy.tenantStorage.enabled=true" "tenancy.tenantStorage.enabled=true,tenancy.tenantStorage.capGi=-1" \
  "tenancy.buildCaps.minutes=60" "tenancy.tenantStorage.capGB=400" "tenancy.buildCaps.deadlineMinutes=1.5"; do
  if helm template infrared "$chart" -n infrared --set "$keys" >/dev/null 2>&1; then bad "the schema took $keys"
  else ok "the schema refuses $keys"; fi
done
if [[ "$(rules_on defaults kpack.io)" == *builds* ]] && [[ "$(rules_on defaults '')" == *persistentvolumeclaims* ]]; then
  ok "the operator may read kpack's Builds and the volumes"
else bad "the operator's ClusterRole lacks the caps' rules: $(rules_on defaults kpack.io) $(rules_on defaults '')"; fi

step "a build cache's limit (registry.buildCacheLimit; workspace TODO 1078)"
# Empty by default: nothing handed to the operator. Set: one variable, the size
# as given, to the operator alone, and no object of its own. The operator
# refuses to start on a size it cannot read, or on one under 1Mi, as a number
# without its unit is, so the schema refuses it first.
own_registry=(--set registry.address=10.43.0.50:5000)
helm template infrared "$chart" -n infrared --include-crds "${own_registry[@]}" >"$out/own-registry.yaml"
helm template infrared "$chart" -n infrared --include-crds "${own_registry[@]}" --set registry.buildCacheLimit=2Gi >"$out/cache-limit.yaml"
check own-registry.yaml "INFRARED_BUILD_CACHE_LIMIT handed to nobody by default" INFRARED_BUILD_CACHE_LIMIT 0
check cache-limit.yaml "INFRARED_BUILD_CACHE_LIMIT handed on once" 'name: INFRARED_BUILD_CACHE_LIMIT$' 1
if [[ "$(openv cache-limit INFRARED_BUILD_CACHE_LIMIT)" == "2Gi" ]]; then ok "the limit handed to the operator as given"
else bad "INFRARED_BUILD_CACHE_LIMIT is '$(openv cache-limit INFRARED_BUILD_CACHE_LIMIT)'"; fi
if [[ "$(objects cache-limit)" == "$(objects own-registry)" ]]; then ok "the limit renders no object of its own"
else bad "the limit renders objects of its own: $(diff <(objects own-registry) <(objects cache-limit) | tr '\n' ' ')"; fi
if helm lint --strict "$chart" "${install[@]}" "${own_registry[@]}" --set registry.buildCacheLimit=512Mi >"$out/lint.log" 2>&1; then
  ok "lint install with a build cache's limit"
else cat "$out/lint.log"; bad "lint install with a build cache's limit"; fi
refuse "a build cache's limit without the install's registry fails" "registry.buildCacheLimit needs registry.address" \
  --set registry.buildCacheLimit=2Gi
for size in 2 0Gi -2Gi 1.5Gi 2GiB 512Ki lots; do
  refuse "a build cache's limit of $size fails" "at '/registry/buildCacheLimit'" "${own_registry[@]}" --set-string "registry.buildCacheLimit=$size"
done

step "Dockerfile builds (operator.dockerfileBuilds; infrared-docs-internal ADR 0123)"
# Off by default: nothing handed to the operator, so a repo with a Dockerfile
# builds with kpack, as today. On: one variable, the compact JSON the operator
# reads, with the images only when set, and no object of its own. On without
# the builds' sandbox runtime fails the render; an image by tag alone, or a
# registry that is not a host, the schema refuses.
pin="@sha256:$(printf 'a%.0s' {1..64})"
df_on=(--set operator.dockerfileBuilds.enabled=true --set builds.placement.runtimeClassName=gvisor)
helm template infrared "$chart" -n infrared --include-crds "${df_on[@]}" \
  --set "operator.dockerfileBuilds.registries={ghcr.io,docker.io}" \
  --set "operator.dockerfileBuilds.buildkitImage=docker.io/moby/buildkit:rootless$pin" >"$out/dockerfile.yaml"
helm template infrared "$chart" -n infrared "${df_on[@]}" >"$out/dockerfile-bare.yaml"
check defaults.yaml "INFRARED_DOCKERFILE_BUILDS handed to nobody by default" INFRARED_DOCKERFILE_BUILDS 0
if [[ "$(openv dockerfile INFRARED_DOCKERFILE_BUILDS)" == "{\"buildkitImage\":\"docker.io/moby/buildkit:rootless$pin\",\"enabled\":true,\"registries\":[\"ghcr.io\",\"docker.io\"]}" ]] \
  && [[ "$(openv dockerfile-bare INFRARED_DOCKERFILE_BUILDS)" == '{"enabled":true,"registries":[]}' ]]; then
  ok "Dockerfile builds handed to the operator as the JSON it reads"
else bad "INFRARED_DOCKERFILE_BUILDS is '$(openv dockerfile INFRARED_DOCKERFILE_BUILDS)', bare '$(openv dockerfile-bare INFRARED_DOCKERFILE_BUILDS)'"; fi
if [[ "$(objects dockerfile)" == "$(objects defaults)" ]]; then ok "Dockerfile builds render no object of their own"
else bad "Dockerfile builds render objects of their own: $(diff <(objects defaults) <(objects dockerfile) | tr '\n' ' ')"; fi
if helm template infrared "$chart" -n infrared --set operator.dockerfileBuilds.enabled=true >/dev/null 2>"$out/dockerfile-fail.log"; then
  bad "Dockerfile builds rendered without the builds' sandbox runtime"
elif grep -q "builds.placement.runtimeClassName" "$out/dockerfile-fail.log"; then ok "Dockerfile builds refused without the builds' sandbox runtime, saying why"
else bad "Dockerfile builds refused without saying why: $(cat "$out/dockerfile-fail.log")"; fi
for keys in "operator.dockerfileBuilds.buildkitImage=docker.io/moby/buildkit:rootless" \
  "operator.dockerfileBuilds.craneImage=gcr.io/go-containerregistry/crane:debug" \
  "operator.dockerfileBuilds.registries={https://ghcr.io}" "operator.dockerfileBuilds.registry=ghcr.io"; do
  if helm template infrared "$chart" -n infrared "${df_on[@]}" --set "$keys" >/dev/null 2>&1; then bad "the schema took $keys"
  else ok "the schema refuses $keys"; fi
done
if [[ "$(rules_on defaults networking.k8s.io)" == *networkpolicies* ]] && [[ "$(rules_on defaults gateway.networking.k8s.io)" == *gateways* ]]; then
  ok "the operator may write the build's fence and read the edge's addresses"
else bad "the operator's ClusterRole lacks the Dockerfile builds' rules: $(rules_on defaults networking.k8s.io) $(rules_on defaults gateway.networking.k8s.io)"; fi

step "the Go build cache, and from Gitea (runner.goCache, runner.goCache.gitea; workspace TODO 1371)"
# Off by default: nothing handed to the operator. On: INFRARED_RUNNER_GO_CACHE, {} or with maxSize alone, as before
# runner.goCache.gitea. That on adds the module prefixes the fills fetch from Gitea, with no object of its own, and
# needs the cache on, the chart's Gitea and the steps' own Gitea user. A prefix or an owner that is not one the schema
# refuses.
gc_on=(--set registry.address=10.66.0.50:5000 --set runner.goCache.enabled=true)
gc_steps=("${gc_on[@]}" --set gitea.enabled=true --set runner.giteaStepsUser.enabled=true)
helm template infrared "$chart" -n infrared "${gc_on[@]}" >"$out/go-cache.yaml"
helm template infrared "$chart" -n infrared "${gc_on[@]}" --set runner.goCache.maxSize=2Gi >"$out/go-cache-max.yaml"
helm template infrared "$chart" -n infrared "${gc_steps[@]}" >"$out/go-cache-gitea-off.yaml"
helm template infrared "$chart" -n infrared "${gc_steps[@]}" --set runner.goCache.gitea.enabled=true \
  --set-json 'runner.goCache.gitea.modules={"github.com/darkshiftio":"darkshift"}' >"$out/go-cache-gitea.yaml"
helm template infrared "$chart" -n infrared "${gc_steps[@]}" --set runner.goCache.gitea.enabled=true >"$out/go-cache-gitea-bare.yaml"
check defaults.yaml "INFRARED_RUNNER_GO_CACHE handed to nobody by default" INFRARED_RUNNER_GO_CACHE 0
if [[ "$(openv go-cache INFRARED_RUNNER_GO_CACHE)" == '{}' ]] && [[ "$(openv go-cache-max INFRARED_RUNNER_GO_CACHE)" == '{"maxSize":"2Gi"}' ]] \
  && [[ "$(openv go-cache-gitea-off INFRARED_RUNNER_GO_CACHE)" == '{}' ]]; then
  ok "the Go build cache handed to the operator as before runner.goCache.gitea"
else bad "INFRARED_RUNNER_GO_CACHE is '$(openv go-cache INFRARED_RUNNER_GO_CACHE)', with maxSize '$(openv go-cache-max INFRARED_RUNNER_GO_CACHE)', with Gitea and runner.goCache.gitea off '$(openv go-cache-gitea-off INFRARED_RUNNER_GO_CACHE)'"; fi
if [[ "$(openv go-cache-gitea INFRARED_RUNNER_GO_CACHE)" == '{"gitea":{"modules":{"github.com/darkshiftio":"darkshift"}}}' ]] \
  && [[ "$(openv go-cache-gitea-bare INFRARED_RUNNER_GO_CACHE)" == '{"gitea":{"modules":{}}}' ]]; then
  ok "runner.goCache.gitea handed to the operator as the JSON it reads"
else bad "INFRARED_RUNNER_GO_CACHE is '$(openv go-cache-gitea INFRARED_RUNNER_GO_CACHE)', bare '$(openv go-cache-gitea-bare INFRARED_RUNNER_GO_CACHE)'"; fi
if [[ "$(objects go-cache-gitea)" == "$(objects go-cache-gitea-off)" ]]; then ok "runner.goCache.gitea renders no object of its own"
else bad "runner.goCache.gitea renders objects of its own: $(diff <(objects go-cache-gitea-off) <(objects go-cache-gitea) | tr '\n' ' ')"; fi
refuse "runner.goCache.gitea without runner.goCache fails" "runner.goCache.gitea.enabled needs runner.goCache.enabled" \
  --set runner.goCache.gitea.enabled=true
refuse "runner.goCache.gitea without the steps' own Gitea user fails" \
  "runner.goCache.gitea.enabled needs gitea.enabled and runner.giteaStepsUser.enabled" \
  "${gc_on[@]}" --set gitea.enabled=true --set runner.goCache.gitea.enabled=true
for modules in '{"github.com/":"darkshift"}' '{"github.com":"darkshift"}' '{"GitHub.com/darkshiftio":"darkshift"}' \
  '{"github.com/darkshiftio":"dark shift"}' '{"github.com/darkshiftio":""}'; do
  if helm template infrared "$chart" -n infrared "${gc_steps[@]}" --set runner.goCache.gitea.enabled=true \
    --set-json "runner.goCache.gitea.modules=$modules" >/dev/null 2>&1; then bad "the schema took runner.goCache.gitea.modules $modules"
  else ok "the schema refuses runner.goCache.gitea.modules $modules"; fi
done

step "the GitHub team sync's handed-over teams (operator.teamSync.adopt; workspace TODO 1361)"
# Empty by default: nothing handed to the operator, so the sync adds no one to a
# team Infrared did not make. Listed: one variable, the compact JSON the
# operator reads, and no object of its own. A key, a forge or a name the
# operator does not read, or an entry without one it needs, the schema refuses;
# a team handed to two access groups, or an access group handed two teams, the
# render refuses, as the operator stops at start on either.
adopt='[{"org":"acme","accessGroup":"platform","forge":"github","owner":"acme-corp","team":"platform"}]'
helm template infrared "$chart" -n infrared --include-crds --set-json "operator.teamSync.adopt=$adopt" >"$out/team-sync-adopt.yaml"
check defaults.yaml "INFRARED_TEAM_SYNC_ADOPT handed to nobody by default" INFRARED_TEAM_SYNC_ADOPT 0
if [[ "$(openv team-sync-adopt INFRARED_TEAM_SYNC_ADOPT)" == '[{"accessGroup":"platform","forge":"github","org":"acme","owner":"acme-corp","team":"platform"}]' ]]; then
  ok "the handed-over teams reach the operator as the JSON it reads"
else bad "INFRARED_TEAM_SYNC_ADOPT is '$(openv team-sync-adopt INFRARED_TEAM_SYNC_ADOPT)'"; fi
if [[ "$(objects team-sync-adopt)" == "$(objects defaults)" ]]; then ok "the handed-over teams render no object of their own"
else bad "the handed-over teams render objects of their own: $(diff <(objects defaults) <(objects team-sync-adopt) | tr '\n' ' ')"; fi
for json in '[{"org":"acme","accessGroup":"platform","forge":"gitea","owner":"acme-corp","team":"platform"}]' \
  '[{"org":"acme","accessGroup":"platform","forge":"github","owner":"acme-corp","team":"platform","role":"admin"}]' \
  '[{"org":"acme","accessGroup":"platform","forge":"github","owner":"acme-corp","team":"Platform Team"}]' \
  '[{"org":"acme","accessGroup":"platform","forge":"github","team":"platform"}]' \
  '[{"org":"Acme Corp","accessGroup":"platform","forge":"github","owner":"acme-corp","team":"platform"}]' \
  '[{"org":"acme","accessGroup":"-platform","forge":"github","owner":"acme-corp","team":"platform"}]'; do
  if helm template infrared "$chart" -n infrared --set-json "operator.teamSync.adopt=$json" >/dev/null 2>&1; then bad "the schema took operator.teamSync.adopt=$json"
  else ok "the schema refuses operator.teamSync.adopt=$json"; fi
done
refuse "a team handed to two access groups fails the render" \
  "operator.teamSync.adopt[1]: the team Acme-Corp/platform is handed to access group platform of org acme already" \
  --set-json 'operator.teamSync.adopt=[{"org":"acme","accessGroup":"platform","forge":"github","owner":"acme-corp","team":"platform"},{"org":"acme","accessGroup":"devs","forge":"github","owner":"Acme-Corp","team":"platform"}]'
refuse "an access group handed two teams fails the render" \
  "operator.teamSync.adopt[1]: access group platform of org acme is handed acme-corp/platform already" \
  --set-json 'operator.teamSync.adopt=[{"org":"acme","accessGroup":"platform","forge":"github","owner":"acme-corp","team":"platform"},{"org":"acme","accessGroup":"platform","forge":"github","owner":"acme-corp","team":"admins"}]'

step "the chat with the install's support desk (supportChat; workspace TODO 668)"
# Empty by default: no variable, volume or mount, so an install that sets nothing
# renders as before. Set: one variable each for the API alone, the address's
# trailing slash trimmed and the orgs that opted in comma-separated; and the
# inbox's key from the Secret it names, as a file, through a volume that is
# optional, so an install without the Secret still starts, and never a subPath,
# so the kubelet writes a rotated key in place, which the API reads at every
# call. No object of its own: the Secret is the install's.
chat=(--set supportChat.baseUrl=https://support.example.com/ --set supportChat.websiteToken=ciWebsiteToken0123
  --set supportChat.install=hosted --set 'supportChat.orgs={zeta,acme}' --set supportChat.hmacKeySecret.name=ci-support-chat)
helm template infrared "$chart" -n infrared --include-crds "${chat[@]}" >"$out/support-chat.yaml"
helm template infrared "$chart" -n infrared --set supportChat.hmacKeySecret.name=ci-support-chat \
  --set supportChat.hmacKeySecret.key=inbox-key --set summaryvideo.enabled=false >"$out/support-chat-key.yaml"
if helm lint --strict "$chart" "${install[@]}" "${chat[@]}" >"$out/lint.log" 2>&1; then ok "lint install with the support chat"
else cat "$out/lint.log"; bad "lint install with the support chat"; fi
check defaults.yaml "the support chat handed to nobody by default" 'INFRARED_SUPPORT_CHAT_' 0
check defaults.yaml "...and nothing mounted for it" 'support-chat' 0
chat_vars() { yq -r 'select(.kind == "Deployment" and .metadata.name == "infrared-api") | .spec.template.spec.containers[0].env[]
  | select(.name | test("^INFRARED_SUPPORT_CHAT_")) | .name + "=" + .value' "$out/$1.yaml"; }
want_chat_vars='INFRARED_SUPPORT_CHAT_BASE_URL=https://support.example.com
INFRARED_SUPPORT_CHAT_WEBSITE_TOKEN=ciWebsiteToken0123
INFRARED_SUPPORT_CHAT_INSTALL=hosted
INFRARED_SUPPORT_CHAT_ORGS=zeta,acme
INFRARED_SUPPORT_CHAT_HMAC_KEY_FILE=/var/run/infrared/support-chat/hmac-key'
if [[ "$(chat_vars support-chat)" == "$want_chat_vars" ]]; then
  ok "each value handed to the API, the address's trailing slash trimmed, the orgs comma-separated, the key as a file"
else bad "the API's support chat variables are: $(chat_vars support-chat | tr '\n' ' ')"; fi
if [[ "$(chat_vars support-chat-key)" == "INFRARED_SUPPORT_CHAT_HMAC_KEY_FILE=/var/run/infrared/support-chat/hmac-key" ]]; then
  ok "the key's Secret alone renders its file alone"
else bad "the key's Secret alone renders: $(chat_vars support-chat-key | tr '\n' ' ')"; fi
for d in infrared-operator infrared-mcp infrared; do
  if [[ "$(objn support-chat Deployment "$d" 'INFRARED_SUPPORT_CHAT_|support-chat')" == 0 ]]; then ok "$d gets nothing of the chat"
  else bad "$d gets the chat's variables or its key"; fi
done
# chat_obj <render> <volumes|volumeMounts>: the API's support-chat entry, as one line of JSON.
chat_obj() {
  local path=".spec.template.spec.volumes[]"
  [[ "$2" == volumeMounts ]] && path=".spec.template.spec.containers[0].volumeMounts[]"
  yq -o=json -I=0 "select(.kind == \"Deployment\" and .metadata.name == \"infrared-api\") | $path | select(.name == \"support-chat\")" "$out/$1.yaml"
}
if [[ "$(chat_obj support-chat volumes)" == '{"name":"support-chat","secret":{"items":[{"key":"hmac-key","path":"hmac-key"}],"optional":true,"secretName":"ci-support-chat"}}' ]] &&
  [[ "$(chat_obj support-chat volumeMounts)" == '{"mountPath":"/var/run/infrared/support-chat","name":"support-chat","readOnly":true}' ]]; then
  ok "the key's Secret mounted optional, its key alone as hmac-key, read-only and never through a subPath"
else bad "the key's volume is $(chat_obj support-chat volumes), its mount $(chat_obj support-chat volumeMounts)"; fi
if [[ "$(chat_obj support-chat-key volumes)" == '{"name":"support-chat","secret":{"items":[{"key":"inbox-key","path":"hmac-key"}],"optional":true,"secretName":"ci-support-chat"}}' ]]; then
  ok "another key in the Secret, mounted at the same file, beside no media volume"
else bad "with hmacKeySecret.key inbox-key the volume is $(chat_obj support-chat-key volumes)"; fi
if [[ "$(objn support-chat Deployment infrared-api '^            - mountPath: /var/lib/infrared/media$')" == 1 ]]; then
  ok "the media volume still mounted beside it"
else bad "the media volume is no longer mounted beside the key's"; fi
if [[ "$(objects support-chat)" == "$(objects defaults)" ]]; then ok "the chat renders no object of its own"
else bad "the chat renders objects of its own: $(diff <(objects defaults) <(objects support-chat) | tr '\n' ' ')"; fi
# "*" opts every org in, as the hosted plane does for its tenants (the owner, 2026-11-16).
helm template infrared "$chart" -n infrared --set supportChat.baseUrl=https://support.example.com --set supportChat.websiteToken=ciWebsiteToken0123 \
  --set supportChat.install=hosted --set 'supportChat.orgs={*}' --set supportChat.hmacKeySecret.name=ci-support-chat >"$out/support-chat-every-org.yaml"
if [[ "$(chat_vars support-chat-every-org | grep ORGS)" == "INFRARED_SUPPORT_CHAT_ORGS=*" ]]; then ok "the chat opts every org in with *"
else bad "the chat with *: $(chat_vars support-chat-every-org | grep ORGS)"; fi
for set in supportChat.baseUrl=support.example.com supportChat.baseUrl=http://support.example.com supportChat.install=Hosted \
  supportChat.install=hosted:plane 'supportChat.orgs={Acme}' 'supportChat.orgs={acme,acme}' 'supportChat.orgs={**}' 'supportChat.orgs={acme*}' 'supportChat.websiteToken=a b' \
  supportChat.hmacKeySecret.key= supportChat.hmacKeySecret.name=CI_Secret supportChat.enabled=true supportChat.hmacKeySecret.namespace=x; do
  if helm template infrared "$chart" -n infrared --set "$set" >/dev/null 2>&1; then bad "the schema took $set"
  else ok "the schema refuses $set"; fi
done

step "the API's cache in Valkey (cache.valkey; workspace TODO 1089)"
# Off by default: no variable, volume or mount, so each API replica keeps its
# cache in its own memory and an install that sets nothing renders as before.
# On (the render valkey, which the operator's half reads too): the address, the
# user when one is set, and the password as a file from
# the Secret passwordSecret names, through a volume that is optional, so the API
# starts without the Secret, and never a subPath, so the kubelet writes a
# rotated password in place. For the API alone, and no object of its own:
# Valkey, its fence and its Secret are the gitops template's.
helm template infrared "$chart" -n infrared --set cache.valkey.enabled=true --set cache.valkey.username=infrared-api \
  --set cache.valkey.address=valkey.cache.svc.cluster.local:6380 --set cache.valkey.passwordSecret.name=ci-valkey \
  --set cache.valkey.passwordSecret.key=api-password >"$out/cache-user.yaml"
helm template infrared "$chart" -n infrared --set cache.valkey.enabled=true --set cache.valkey.passwordSecret.name= >"$out/cache-no-password.yaml"
helm template infrared "$chart" -n infrared --set cache.valkey.username=infrared-api >"$out/cache-off-user.yaml"
if helm lint --strict "$chart" "${install[@]}" --set cache.valkey.enabled=true >"$out/lint.log" 2>&1; then ok "lint install with the cache in Valkey"
else cat "$out/lint.log"; bad "lint install with the cache in Valkey"; fi
check defaults.yaml "the cache handed to nobody by default" 'INFRARED_CACHE_' 0
check defaults.yaml "...and nothing mounted for it" '/var/run/infrared/cache' 0
check cache-off-user.yaml "the cache off renders nothing, whatever else is set" 'INFRARED_CACHE_|/var/run/infrared/cache' 0
cache_vars() { yq -r 'select(.kind == "Deployment" and .metadata.name == "infrared-api") | .spec.template.spec.containers[0].env[]
  | select(.name | test("^INFRARED_CACHE_")) | .name + "=" + .value' "$out/$1.yaml"; }
# cache_obj <render> <volumes|volumeMounts>: the API's cache entry, as one line of JSON.
cache_obj() {
  local path=".spec.template.spec.volumes[]"
  [[ "$2" == volumeMounts ]] && path=".spec.template.spec.containers[0].volumeMounts[]"
  yq -o=json -I=0 "select(.kind == \"Deployment\" and .metadata.name == \"infrared-api\") | $path | select(.name == \"cache\")" "$out/$1.yaml"
}
want_cache_vars='INFRARED_CACHE_ADDRESS=valkey.infrared-cache.svc:6379
INFRARED_CACHE_PASSWORD_FILE=/var/run/infrared/cache/password'
if [[ "$(cache_vars valkey)" == "$want_cache_vars" ]]; then
  ok "on, the API gets the gitops template's Valkey and its password's file, and no user"
else bad "the API's cache variables are: $(cache_vars valkey | tr '\n' ' ')"; fi
want_cache_vars='INFRARED_CACHE_ADDRESS=valkey.cache.svc.cluster.local:6380
INFRARED_CACHE_USERNAME=infrared-api
INFRARED_CACHE_PASSWORD_FILE=/var/run/infrared/cache/password'
if [[ "$(cache_vars cache-user)" == "$want_cache_vars" ]]; then ok "another address, a user and another Secret, each handed on"
else bad "with a user the API's cache variables are: $(cache_vars cache-user | tr '\n' ' ')"; fi
if [[ "$(cache_obj valkey volumes)" == '{"name":"cache","secret":{"items":[{"key":"password","path":"password"}],"optional":true,"secretName":"infrared-valkey"}}' ]] &&
  [[ "$(cache_obj valkey volumeMounts)" == '{"mountPath":"/var/run/infrared/cache","name":"cache","readOnly":true}' ]]; then
  ok "the password's Secret mounted optional, its key alone as password, read-only and never through a subPath"
else bad "the cache's volume is $(cache_obj valkey volumes), its mount $(cache_obj valkey volumeMounts)"; fi
if [[ "$(cache_obj cache-user volumes)" == '{"name":"cache","secret":{"items":[{"key":"api-password","path":"password"}],"optional":true,"secretName":"ci-valkey"}}' ]]; then
  ok "another key in another Secret, mounted at the same file"
else bad "with passwordSecret ci-valkey/api-password the volume is $(cache_obj cache-user volumes)"; fi
if [[ "$(cache_vars cache-no-password)" == "INFRARED_CACHE_ADDRESS=valkey.infrared-cache.svc:6379" ]] &&
  [[ -z "$(cache_obj cache-no-password volumes)" ]]; then ok "no Secret named: no password's file and nothing mounted"
else bad "with no Secret: $(cache_vars cache-no-password | tr '\n' ' ') $(cache_obj cache-no-password volumes)"; fi
if [[ "$(objn valkey Deployment infrared-api '^            - mountPath: /var/lib/infrared/media$')" == 1 ]]; then
  ok "the media volume still mounted beside it"
else bad "the media volume is no longer mounted beside the cache's"; fi
for d in infrared-operator infrared-mcp infrared; do
  if [[ "$(objn valkey Deployment "$d" 'INFRARED_CACHE_(ADDRESS|USERNAME|PASSWORD_FILE)|/var/run/infrared/cache')" == 0 ]]; then ok "$d gets nothing of the API's cache"
  else bad "$d gets the API's cache variables or its password"; fi
done
if [[ "$(objects valkey)" == "$(objects defaults)" ]]; then ok "the cache renders no object of its own"
else bad "the cache renders objects of its own: $(diff <(objects defaults) <(objects valkey) | tr '\n' ' ')"; fi
for set in cache.valkey.address=valkey cache.valkey.address=redis://valkey:6379 cache.valkey.address=Valkey:6379 \
  'cache.valkey.username=a b' cache.valkey.passwordSecret.key= cache.valkey.passwordSecret.name=CI_Secret cache.valkey.tls=true \
  cache.enabled=true cache.valkey.enabled=yes; do
  if helm template infrared "$chart" -n infrared --set "$set" >/dev/null 2>&1; then bad "the schema took $set"
  else ok "the schema refuses $set"; fi
done

step "the metrics' door (observability.metricsAuth, observability.nodeExporterAuth; infrared-docs-internal docs/home-defense.md, step 5)"
# Off by default: nothing handed to anyone, and the API and the operator read
# the store itself. door: the stage and the tokens' audience to the operator
# alone, which the gitops template makes the door from. clients and enforced:
# the API and the operator read and write at the door, each with its own
# projected ServiceAccount token of that audience. node-exporter: one variable.
# Neither renders an object of its own.
for st in door clients enforced; do
  helm template infrared "$chart" -n infrared --include-crds --set "observability.metricsAuth.stage=$st" >"$out/metrics-$st.yaml"
done
helm template infrared "$chart" -n infrared --include-crds --set observability.nodeExporterAuth.enabled=true >"$out/node-exporter-auth.yaml"
helm template infrared "$chart" -n infrared --set observability.metricsAuth.stage=clients \
  --set observability.metricsWriteURL=http://ingest.monitoring.svc:8480/insert/0/prometheus/api/v1/write >"$out/metrics-clients-write.yaml"
helm template infrared "$chart" -n infrared --set observability.metricsAuth.stage=clients --set runner.actors.enabled=true \
  >"$out/metrics-clients-actors.yaml"
if helm lint --strict "$chart" "${install[@]}" --set observability.metricsAuth.stage=enforced --set observability.nodeExporterAuth.enabled=true \
  >"$out/lint.log" 2>&1; then
  ok "lint install with the metrics' door enforced and node-exporter behind its proxy"
else cat "$out/lint.log"; bad "lint install with the metrics' door enforced and node-exporter behind its proxy"; fi
for v in INFRARED_METRICS_AUTH INFRARED_METRICS_TOKEN_AUDIENCE INFRARED_METRICS_TOKEN_FILE INFRARED_NODE_EXPORTER_AUTH; do
  check defaults.yaml "$v handed to nobody by default" "name: $v\$" 0
done
check defaults.yaml "no metrics token mounted by default" '^        - name: metrics-token$' 0
# deployvar <render> <Deployment> <variable>: its value, empty when unset.
deployvar() { yq -r "select(.kind == \"Deployment\" and .metadata.name == \"$2\") | .spec.template.spec.containers[0].env[] | select(.name == \"$3\") | .value" "$out/$1.yaml"; }
# tokenvol <render> <Deployment>: the metrics token's volume and mount, as one line of JSON each.
tokenvol() {
  yq ea -o=json -I=0 "[select(.kind == \"Deployment\" and .metadata.name == \"$2\") | ((.spec.template.spec.volumes[] | select(.name == \"metrics-token\")), (.spec.template.spec.containers[0].volumeMounts[] | select(.name == \"metrics-token\")))]" "$out/$1.yaml"
}
store=http://vmsingle-victoria-metrics-k8s-stack.monitoring.svc:8428
door=http://vmauth-victoria-metrics-k8s-stack.monitoring.svc:8427
tokfile=/var/run/secrets/infrared.darkshift.io/metrics/token
want_tokvol='[{"name":"metrics-token","projected":{"sources":[{"serviceAccountToken":{"audience":"infrared-metrics","expirationSeconds":3600,"path":"token"}}]}},{"mountPath":"/var/run/secrets/infrared.darkshift.io/metrics","name":"metrics-token","readOnly":true}]'
if [[ "$(deployvar metrics-door infrared-operator INFRARED_METRICS_AUTH)" == door ]] &&
  [[ "$(deployvar metrics-door infrared-operator INFRARED_METRICS_TOKEN_AUDIENCE)" == infrared-metrics ]] &&
  [[ "$(deployvar metrics-door infrared-operator INFRARED_METRICS_URL)" == "$store" ]] &&
  [[ "$(deployvar metrics-door infrared-api INFRARED_METRICS_URL)" == "$store" ]] &&
  [[ -z "$(deployvar metrics-door infrared-operator INFRARED_METRICS_TOKEN_FILE)$(deployvar metrics-door infrared-api INFRARED_METRICS_TOKEN_FILE)" ]] &&
  [[ -z "$(deployvar metrics-door infrared-api INFRARED_METRICS_AUTH)" ]] && [[ "$(tokenvol metrics-door infrared-api)$(tokenvol metrics-door infrared-operator)" == '[][]' ]]; then
  ok "door: the stage and the audience to the operator alone; the API and the operator still read the store, with no token"
else bad "door: operator $(deployvar metrics-door infrared-operator INFRARED_METRICS_AUTH)/$(deployvar metrics-door infrared-operator INFRARED_METRICS_URL), api $(deployvar metrics-door infrared-api INFRARED_METRICS_URL)"; fi
for st in clients enforced; do
  if [[ "$(deployvar "metrics-$st" infrared-operator INFRARED_METRICS_AUTH)" == "$st" ]] &&
    [[ "$(deployvar "metrics-$st" infrared-operator INFRARED_METRICS_URL)" == "$door" ]] && [[ "$(deployvar "metrics-$st" infrared-api INFRARED_METRICS_URL)" == "$door" ]] &&
    [[ "$(deployvar "metrics-$st" infrared-operator INFRARED_METRICS_TOKEN_FILE)" == "$tokfile" ]] &&
    [[ "$(deployvar "metrics-$st" infrared-api INFRARED_METRICS_TOKEN_FILE)" == "$tokfile" ]] &&
    [[ "$(tokenvol "metrics-$st" infrared-operator)" == "$want_tokvol" ]] && [[ "$(tokenvol "metrics-$st" infrared-api)" == "$want_tokvol" ]]; then
    ok "$st: the API and the operator read and write at the door, each with its own projected token of the audience"
  else bad "$st: operator $(deployvar "metrics-$st" infrared-operator INFRARED_METRICS_URL) $(tokenvol "metrics-$st" infrared-operator), api $(deployvar "metrics-$st" infrared-api INFRARED_METRICS_URL) $(tokenvol "metrics-$st" infrared-api)"; fi
done
if [[ "$(deployvar metrics-clients-write infrared-api INFRARED_METRICS_WRITE_URL)" == http://ingest.monitoring.svc:8480/insert/0/prometheus/api/v1/write ]] &&
  [[ "$(deployvar metrics-clients-write infrared-api INFRARED_METRICS_TOKEN_FILE)" == "$tokfile" ]]; then
  ok "clients keeps an explicit metricsWriteURL, which the API's token goes to too"
else bad "clients with metricsWriteURL: $(deployvar metrics-clients-write infrared-api INFRARED_METRICS_WRITE_URL)"; fi
opvols() { yq ea -o=json -I=0 '[select(.kind == "Deployment" and .metadata.name == "infrared-operator") | .spec.template.spec.volumes[].name]' "$out/$1.yaml"; }
if [[ "$(opvols metrics-clients-actors)" == '["tmp","substrate-router","metrics-token"]' ]]; then
  ok "the token beside the actors' router certificate"
else bad "the operator's volumes with actors: $(opvols metrics-clients-actors)"; fi
if [[ "$(deployvar node-exporter-auth infrared-operator INFRARED_NODE_EXPORTER_AUTH)" == true ]] &&
  [[ -z "$(deployvar node-exporter-auth infrared-operator INFRARED_METRICS_AUTH)" ]]; then
  ok "node-exporter behind its proxy handed to the operator (INFRARED_NODE_EXPORTER_AUTH), alone"
else bad "INFRARED_NODE_EXPORTER_AUTH is '$(deployvar node-exporter-auth infrared-operator INFRARED_NODE_EXPORTER_AUTH)'"; fi
for f in metrics-enforced node-exporter-auth; do
  if [[ "$(objects "$f")" == "$(objects defaults)" ]]; then ok "$f renders no object of its own"
  else bad "$f renders objects of its own: $(diff <(objects defaults) <(objects "$f") | tr '\n' ' ')"; fi
done
# The chart's gitops-template annotation stays where it is: the stages move no pin.
if [[ "$(grep -c 'infrared.darkshift.io/gitops-template' "$out/metrics-enforced.yaml")" == "$(grep -c 'infrared.darkshift.io/gitops-template' "$out/defaults.yaml")" ]]; then
  ok "the stages leave the chart's gitops-template annotation as it is"
else bad "the stages change the chart's gitops-template annotation"; fi
for set in observability.metricsAuth.stage=on observability.metricsAuth.stage=true observability.metricsAuth.url=vmauth:8427 \
  observability.metricsAuth.url=http://vmauth:8427/api observability.metricsAuth.audience=infrared.metrics observability.metricsAuth.audience= \
  observability.metricsAuth.enabled=true observability.nodeExporterAuth.enabled=yes observability.nodeExporterAuth.on=true; do
  if helm template infrared "$chart" -n infrared --set "$set" >/dev/null 2>&1; then bad "the schema took $set"
  else ok "the schema refuses $set"; fi
done

step "Slack for the install's own alerts (observability.alerts.slack.enabled, platformTokens.alertsSlackWebhook; workspace TODO 1117)"
# Off by default: no variable and no key. On: INFRARED_ALERTS_SLACK=true on the
# operator alone, and no object of its own, since the gitops template makes the
# rest. The webhook, passed with --set-file, renders infrared-platform-tokens
# alone with the key alerts-slack-webhook, trimmed, and nothing with
# existingSecret; anything but a Slack incoming webhook is refused, and the
# refusal never prints it. The fake webhooks here are no Slack's.
printf '  https://hooks.slack.com/services/ci/ci/ci-webhook \n' >"$out/ci-slack-webhook"
printf 'https://example.com/ci-not-slack\n' >"$out/ci-slack-not-slack"
printf 'http://hooks.slack.com/services/ci/ci/ci-plain-http\n' >"$out/ci-slack-plain-http"
printf 'https://hooks.slack.com/services/ci/ci?ci-query\n' >"$out/ci-slack-query"
helm template infrared "$chart" -n infrared --include-crds --set observability.alerts.slack.enabled=true >"$out/alerts-slack.yaml"
helm template infrared "$chart" -n infrared --set-file "platformTokens.alertsSlackWebhook=$out/ci-slack-webhook" >"$out/alerts-slack-webhook.yaml"
helm template infrared "$chart" -n infrared --set-file "platformTokens.alertsSlackWebhook=$out/ci-slack-webhook" \
  --set platformTokens.existingSecret=infrared-platform-tokens >"$out/alerts-slack-webhook-existing.yaml"
if helm lint --strict "$chart" "${install[@]}" --set observability.alerts.slack.enabled=true \
  --set-file "platformTokens.alertsSlackWebhook=$out/ci-slack-webhook" >"$out/lint.log" 2>&1; then
  ok "lint install with Slack and its webhook"
else cat "$out/lint.log"; bad "lint install with Slack and its webhook"; fi
check defaults.yaml "INFRARED_ALERTS_SLACK handed to nobody by default" 'name: INFRARED_ALERTS_SLACK$' 0
check install.yaml "no alerts-slack-webhook without platformTokens.alertsSlackWebhook" '^  alerts-slack-webhook: ' 0
if [[ "$(deployvar alerts-slack infrared-operator INFRARED_ALERTS_SLACK)" == true ]] &&
  [[ -z "$(deployvar alerts-slack infrared-api INFRARED_ALERTS_SLACK)" ]]; then
  ok "Slack handed to the operator (INFRARED_ALERTS_SLACK), alone"
else bad "INFRARED_ALERTS_SLACK is '$(deployvar alerts-slack infrared-operator INFRARED_ALERTS_SLACK)' on the operator, '$(deployvar alerts-slack infrared-api INFRARED_ALERTS_SLACK)' on the API"; fi
if [[ "$(objects alerts-slack)" == "$(objects defaults)" ]]; then ok "Slack renders no object of its own"
else bad "Slack renders objects of its own: $(diff <(objects defaults) <(objects alerts-slack) | tr '\n' ' ')"; fi
check alerts-slack-webhook.yaml "Slack's webhook alone renders infrared-platform-tokens" '^  name: infrared-platform-tokens$' 1
check alerts-slack-webhook-existing.yaml "platformTokens.existingSecret: no infrared-platform-tokens, even with Slack's webhook" '^  name: infrared-platform-tokens$' 0
if [[ "$(secret alerts-slack-webhook infrared-platform-tokens alerts-slack-webhook)" == https://hooks.slack.com/services/ci/ci/ci-webhook ]]; then
  ok "Slack's webhook under key alerts-slack-webhook, whitespace trimmed"
else bad "infrared-platform-tokens' alerts-slack-webhook is not the webhook, trimmed"; fi
for f in ci-slack-not-slack ci-slack-plain-http ci-slack-query; do
  if helm template infrared "$chart" -n infrared --set-file "platformTokens.alertsSlackWebhook=$out/$f" >/dev/null 2>"$out/$f.err"; then
    bad "the render took $f as Slack's webhook"
  elif grep -q 'is not a Slack incoming webhook' "$out/$f.err" && ! grep -qE 'ci-not-slack|ci-plain-http|ci-query' "$out/$f.err"; then
    ok "the render refuses $f as Slack's webhook, without printing it"
  else bad "the render refused $f for another reason, or printed it: $(head -c 300 "$out/$f.err")"; fi
done
for set in observability.alerts.slack.enabled=yes observability.alerts.slack.on=true observability.alerts.enabled=true; do
  if helm template infrared "$chart" -n infrared --set "$set" >/dev/null 2>&1; then bad "the schema took $set"
  else ok "the schema refuses $set"; fi
done

step "install conformance and the private edge (conformance.installs.enabled, installation.privateEdge; infrared-docs-internal ADR 0100)"
# Off by default: no variable, so an install that sets neither renders as
# before. Each switch renders beside the same values with it off, the
# generated Secrets fixed, and the two renders differ by exactly the operator's
# variables it adds: install conformance its three, the private edge its one.
# The drill's images alone hand nothing on. The refusals follow, each with its
# reason, and none prints a credential.
fixed_secrets=(--set "setup.token=ci-setup,session.key=ci-session,mcp.token=ci-mcp,mcp.access.token=ci-mcp-access")
# The drill runs the platform's own ir, cli.image, shaped as the components'
# images are, whose tag and digest the platform release pins (item 1.9):
# rendered as theirs, under the registry.
drill_digest=sha256:0000000000000000000000000000000000000000000000000000000000000051
drill_pin=(--set cli.image.tag=v0.2.0-rc.14 --set "cli.image.digest=$drill_digest")
drill_image="us-central1-docker.pkg.dev/darkshift-preprod/infrared/infrared-cli:v0.2.0-rc.14@$drill_digest"
tools_image="$(yq '.conformance.drill.toolsImage' "$chart/values.yaml")"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" >"$out/conformance-off.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" --set conformance.installs.enabled=true \
  "${drill_pin[@]}" >"$out/install-conformance.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${drill_pin[@]}" \
  --set conformance.drill.toolsImage=registry.example.com/alpine/k8s:1.37.0@sha256:0000000000000000000000000000000000000000000000000000000000000052 \
  >"$out/install-conformance-images.yaml"
# The same pin from another registry, as an install outside the cloud's default
# names every component's: the drill's image follows image.registry.
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" --set conformance.installs.enabled=true \
  "${drill_pin[@]}" >"$out/install-conformance-ghcr.yaml"
envs install-conformance-ghcr
# A throwaway install's edge, as install conformance's values set it: a Gateway
# edge with its previews under a name never published, then kept inside the
# cluster; and what Argo CD renders once it adopts that install, whose
# infrared Application carries installation.privateEdge (template v0.1.44).
edge_gateway=(--set installation.edge=gateway --set installation.previews.domain=conf-irgke-1127-1600.conformance.darkshift.io
  --set installation.previews.signInURL=https://conf-irgke-1127-1600.conformance.darkshift.io)
private_edge=("${edge_gateway[@]}" --set installation.privateEdge=true)
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${edge_gateway[@]}" >"$out/private-edge-off.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${private_edge[@]}" >"$out/private-edge.yaml"
helm template infrared "$chart" -n infrared "${adopted[@]}" "${private_edge[@]}" >"$out/private-edge-adopted.yaml"
envs private-edge-adopted
if helm lint --strict "$chart" --set conformance.installs.enabled=true "${drill_pin[@]}" >"$out/lint.log" 2>&1; then
  ok "lint with install conformance on"
else cat "$out/lint.log"; bad "lint with install conformance on"; fi
if helm lint --strict "$chart" "${private_edge[@]}" >"$out/lint.log" 2>&1; then ok "lint with the private edge"
else cat "$out/lint.log"; bad "lint with the private edge"; fi
# added <off> <on>: what <on> adds to <off>, comments aside, each variable as
# NAME=value. A line <on> drops, or adds that is no variable, comes out as it
# is, so it never matches.
added() {
  { diff "$out/$1.yaml" "$out/$2.yaml" || true; } | sed -n -e 's/^> //p' -e '/^< /p' | { grep -vE '^ +#' || true; } |
    awk '/^ +- name: [A-Z0-9_]+$/ {n = $3; next}
      n && /^ +value: / {sub(/^ +value: /, ""); print n "=" $0; n = ""; next}
      {if (n) print "- name: " n; print; n = ""}'
}
check defaults.env "no install conformance by default" '^INFRARED_CONFORMANCE_' 0
check install.env "no install conformance in an install's values that do not ask for it" '^INFRARED_CONFORMANCE_' 0
if [[ "$(added conformance-off install-conformance)" == "INFRARED_CONFORMANCE_INSTALLS=\"true\"
INFRARED_CONFORMANCE_DRILL_IMAGE=\"$drill_image\"
INFRARED_CONFORMANCE_DRILL_TOOLS_IMAGE=\"$tools_image\"" ]]; then
  ok "conformance.installs.enabled adds the switch and the drill's two images to the operator, and nothing else"
else bad "conformance.installs.enabled adds otherwise: $(added conformance-off install-conformance | tr '\n' ' ')"; fi
if cmp -s "$out/conformance-off.yaml" "$out/install-conformance-images.yaml"; then
  ok "the drill's images alone hand nothing on: the render is the switch's off render byte for byte"
else bad "the drill's images change the render without conformance.installs.enabled"; fi
if [[ "$tools_image" == "$(yq '.registryToken.image' "$chart/values.yaml")" ]]; then
  ok "the drill's tools image is registryToken.image's alpine/k8s, by the same digest"
else bad "conformance.drill.toolsImage is not registryToken.image: change them together"; fi
has install-conformance-ghcr.env "the drill's image is under image.registry, as the components' images are" \
  "INFRARED_CONFORMANCE_DRILL_IMAGE=\"ghcr.io/darkshiftio/infrared-cli:v0.2.0-rc.14@$drill_digest\""
# The platform release pins cli.image as it pins the components' images: the
# platform Product's component cli (repo infrared-cli, its values key its name)
# at infrared-core.cli.image.tag and .digest in the umbrella chart's values
# (infrared-docs-internal ADR 0100, item 1.9). An umbrella shaped as the
# operator scaffolds and releases it, wrapping this chart as packaged: its
# values pass the schema, and with the switch on the drill runs the release's
# own ir image.
umbrella_drill="$out/umbrella-drill"
rm -rf "$umbrella_drill"
mkdir -p "$umbrella_drill/charts"
helm package "$chart" -d "$umbrella_drill/charts" >/dev/null
cat >"$umbrella_drill/Chart.yaml" <<EOF
apiVersion: v2
name: infrared
type: application
version: 0.2.0-rc.15
appVersion: v0.2.0-rc.15
dependencies:
  - name: infrared-core
    version: $(awk '/^version:/{print $2}' "$chart/Chart.yaml")
    repository: oci://us-central1-docker.pkg.dev/darkshift-preprod/infrared/charts
EOF
cat >"$umbrella_drill/values.yaml" <<'EOF'
global:
  deployedChart:
    name: infrared
    version: 0.2.0-rc.15
    subchart: infrared-core
infrared-core:
  nameOverride: infrared
  operator:
    image:
      tag: v0.2.0-rc.15
      digest: sha256:0000000000000000000000000000000000000000000000000000000000000061
  cli:
    image:
      tag: v0.2.0-rc.15
      digest: sha256:0000000000000000000000000000000000000000000000000000000000000062
EOF
if helm template infrared "$umbrella_drill" -n infrared >"$out/umbrella-drill.yaml" 2>"$out/umbrella-drill.log"; then
  ok "the umbrella's values with cli.image's pin, as the platform release writes them, pass the schema"
else cat "$out/umbrella-drill.log"; bad "the umbrella's values with cli.image's pin fail the render"; fi
envs umbrella-drill
check umbrella-drill.env "under the umbrella, cli.image's pin alone hands nothing on" '^INFRARED_CONFORMANCE_' 0
if helm template infrared "$umbrella_drill" -n infrared --set infrared-core.conformance.installs.enabled=true \
  >"$out/umbrella-drill-on.yaml" 2>"$out/umbrella-drill.log"; then
  envs umbrella-drill-on
  has umbrella-drill-on.env "under the umbrella the drill runs the release's ir image, by its tag and digest" \
    'INFRARED_CONFORMANCE_DRILL_IMAGE="us-central1-docker.pkg.dev/darkshift-preprod/infrared/infrared-cli:v0.2.0-rc.15@sha256:0000000000000000000000000000000000000000000000000000000000000062"'
else cat "$out/umbrella-drill.log"; bad "the umbrella with install conformance on fails the render"; fi
check defaults.env "no private edge by default" '^INFRARED_PRIVATE_EDGE=' 0
check install.env "no private edge on a Gateway edge unless installation.privateEdge is set" '^INFRARED_PRIVATE_EDGE=' 0
if [[ "$(added private-edge-off private-edge)" == 'INFRARED_PRIVATE_EDGE="true"' ]]; then
  ok "installation.privateEdge adds INFRARED_PRIVATE_EDGE to the operator, and nothing else"
else bad "installation.privateEdge adds otherwise: $(added private-edge-off private-edge | tr '\n' ' ')"; fi
has private-edge-adopted.env "after adoption the operator still gets the private edge" 'INFRARED_PRIVATE_EDGE="true"'
has private-edge-adopted.env "...beside its Gateway edge" 'INFRARED_EDGE="gateway"'
# A workload cluster's own edge (edge.workloadClusters, infrared-docs-internal
# ADR 0104 D2): off by default, one variable when on.
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${edge_gateway[@]}" --set edge.workloadClusters=true >"$out/zone-edges.yaml"
check defaults.env "no workload clusters' edges by default" '^INFRARED_EDGE_WORKLOAD_CLUSTERS=' 0
if [[ "$(added private-edge-off zone-edges)" == 'INFRARED_EDGE_WORKLOAD_CLUSTERS="true"' ]]; then
  ok "edge.workloadClusters adds INFRARED_EDGE_WORKLOAD_CLUSTERS to the operator, and nothing else"
else bad "edge.workloadClusters adds otherwise: $(added private-edge-off zone-edges | tr '\n' ' ')"; fi
# A zone behind sign-in answers only a visit the check let in
# (edge.checkedVisits): off by default, one variable when on.
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${edge_gateway[@]}" --set edge.checkedVisits=true >"$out/checked-visits.yaml"
check defaults.env "zones leave the sign-in check to the edge by default" '^INFRARED_EDGE_CHECKED_VISITS=' 0
if [[ "$(added private-edge-off checked-visits)" == 'INFRARED_EDGE_CHECKED_VISITS="true"' ]]; then
  ok "edge.checkedVisits adds INFRARED_EDGE_CHECKED_VISITS to the operator, and nothing else"
else bad "edge.checkedVisits adds otherwise: $(added private-edge-off checked-visits | tr '\n' ' ')"; fi
# How often one visitor may ask (edge.visitorLimit): off by default, one variable
# with a mode, holding the header that names a visitor; without the header, or with
# a mode, a figure or a key it does not take, the render fails.
limit=(-f "$chart/ci/visitor-limit-values.yaml")
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${edge_gateway[@]}" "${limit[@]}" --set edge.visitorLimit.mode= >"$out/visitor-limit-off.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${edge_gateway[@]}" "${limit[@]}" >"$out/visitor-limit.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${edge_gateway[@]}" --set api.clientAddressHeader=X-Real-IP \
  --set edge.visitorLimit.mode=count --set edge.visitorLimit.zones=300 >"$out/visitor-count.yaml"
check defaults.env "no limit on how often a visitor asks by default" '^INFRARED_EDGE_VISITOR_LIMIT=' 0
want='INFRARED_EDGE_VISITOR_LIMIT="{\"header\":\"CF-Connecting-IP\",\"infrared\":600,\"mode\":\"refuse\",\"spare\":[\"192.0.2.7\",\"198.51.100.0/24\"],\"zones\":1200}"'
if [[ "$(added visitor-limit-off visitor-limit)" == "$want" ]]; then
  ok "edge.visitorLimit adds INFRARED_EDGE_VISITOR_LIMIT to the operator, and nothing else"
else bad "edge.visitorLimit adds otherwise: $(added visitor-limit-off visitor-limit | tr '\n' ' ')"; fi
envs visitor-count
has visitor-count.env "count, another header and a figure of its own, no address spared" \
  'INFRARED_EDGE_VISITOR_LIMIT="{\"header\":\"X-Real-IP\",\"infrared\":600,\"mode\":\"count\",\"spare\":[],\"zones\":300}"'
refuse "a visitor's limit without a client address header fails" \
  "edge.visitorLimit needs api.clientAddressHeader" --set edge.visitorLimit.mode=refuse
refuse "a visitor's limit with another mode fails" "at '/edge/visitorLimit/mode'" "${limit[@]}" --set edge.visitorLimit.mode=on
refuse "a visitor's limit of no request fails" "at '/edge/visitorLimit/zones'" "${limit[@]}" --set edge.visitorLimit.zones=0
refuse "a key edge.visitorLimit does not take fails" "at '/edge/visitorLimit'" "${limit[@]}" --set edge.visitorLimit.burst=5
# The CRDs, from the operator that reads them (infrared-operator api/v0.158.0):
# the Installation's spec.privateEdge, the Cluster's spec.register, which
# cannot change, the ConformanceSuite's spec.install with spec.workload
# optional, and the run's new status.
crd_at() { # crd_at <plural> <yq expression>: that expression of the CRD's schema, once
  yq ea -N -o json -I0 "[select(.kind == \"CustomResourceDefinition\" and .metadata.name == \"$1.infrared.darkshift.io\")] | .[0]
  | .spec.versions[0].schema.openAPIV3Schema | $2" "$out/defaults.yaml"; }
if [[ "$(crd_at installations '.properties.spec.properties.privateEdge.type')" == '"boolean"' ]]; then
  ok "the Installation CRD has spec.privateEdge, a bool"
else bad "the Installation CRD lacks spec.privateEdge (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at clusters '.properties.spec.properties.register.type')" == '"boolean"' ]] &&
   [[ "$(crd_at clusters '[.properties.spec["x-kubernetes-validations"][].message] | any_c(. == "register cannot change: it is set when the Cluster is made")')" == true ]]; then
  ok "the Cluster CRD has spec.register, which cannot change"
else bad "the Cluster CRD lacks spec.register or its rule (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at conformancesuites '.properties.spec.properties.install.properties | keys | sort')" == '["backup","chart","content","domain","loss","steps","subchart","templateVersion","valuesFrom","version"]' ]] &&
   [[ "$(crd_at conformancesuites '.properties.spec.required')" == '["monthlyCapUSD","templates"]' ]]; then
  ok "the ConformanceSuite CRD has spec.install, and spec.workload is optional"
else bad "the ConformanceSuite CRD lacks spec.install, or still requires spec.workload (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at conformanceruns '.properties.status.properties | keys | [.[] | select(. == "restoreCluster" or . == "point" or . == "window" or . == "projection" or . == "checks")] | sort')" == \
  '["checks","point","projection","restoreCluster","window"]' ]]; then
  ok "the ConformanceRun CRD has the install run's status: the restore's cluster, the point, the window, the projection and the checks"
else bad "the ConformanceRun CRD lacks an install run's status (run hack/sync-operator.sh)"; fi
# An install run (ADR 0100) makes its drill's Job, ConfigMap and Secrets in the
# release namespace and reads the drill's log, the Installation and the
# CloudAccounts: the operator's ClusterRole, synced from its markers, grants it.
operator_may() { # operator_may <API group> <resource> <verb>...: an explicit rule grants each
  local verbs v
  verbs="$(yq "select(.kind == \"ClusterRole\" and .metadata.name == \"infrared-operator\") | .rules[]
    | select(.apiGroups[] == \"$1\") | select(.resources[] == \"$2\") | .verbs[]" "$out/defaults.yaml")"
  shift 2
  for v in "$@"; do grep -qxF -- "$v" <<<"$verbs" || return 1; done
}
if operator_may batch jobs create get list watch delete && operator_may '' configmaps create get list update patch delete &&
   operator_may '' secrets create get list update patch delete && operator_may '' pods/log get &&
   operator_may infrared.darkshift.io installations get && operator_may infrared.darkshift.io cloudaccounts get list watch &&
   operator_may infrared.darkshift.io clusters create get delete; then
  ok "the operator may run an install run's drill: Jobs, ConfigMaps, Secrets, pods' logs, the Installation, CloudAccounts and Clusters"
else bad "the operator's ClusterRole lacks what an install run needs (run hack/sync-operator.sh)"; fi
refuse "install conformance without cli.image's tag or digest fails" \
  "conformance.installs.enabled needs cli.image.tag or cli.image.digest, the platform's own ir image" \
  --set conformance.installs.enabled=true
refuse "install conformance without the drill's tools image fails" \
  "conformance.installs.enabled needs conformance.drill.toolsImage, the image the drill copies kubectl and helm from" \
  --set conformance.installs.enabled=true "${drill_pin[@]}" --set conformance.drill.toolsImage=
refuse "conformance.installs.enabled as a string fails" "at '/conformance/installs/enabled'" --set-string conformance.installs.enabled=true
refuse "conformance.drill.image, where alpha.290 kept the drill's image, fails" \
  "at '/conformance/drill': additional properties 'image' not allowed" --set "conformance.drill.image=$drill_image"
refuse "a cli.image digest that is no sha256 fails" "at '/cli/image/digest'" --set cli.image.digest=v0.2.0-rc.14
refuse "a cli.image with no repository fails" "at '/cli/image/repository'" --set cli.image.repository=
refuse "a key of cli.image the chart does not read fails" "at '/cli/image'" --set cli.image.registry=ghcr.io/darkshiftio
refuse "a key of cli the chart does not read fails" "at '/cli'" --set cli.enabled=true
refuse "a tools image not pinned by digest fails" "at '/conformance/drill/toolsImage'" --set conformance.drill.toolsImage=alpine/k8s:1.37.0
refuse "a key of conformance the operator does not read fails" "at '/conformance/installs'" --set conformance.installs.schedule=24h
refuse "installation.privateEdge as a string fails" "at '/installation/privateEdge'" --set-string installation.privateEdge=true
refuse "the private edge on the default edge, Traefik, fails" "installation.privateEdge needs installation.edge gateway" \
  --set installation.privateEdge=true
refuse "the private edge on traefik, named, fails" "installation.privateEdge needs installation.edge gateway" \
  --set installation.edge=traefik --set installation.privateEdge=true
refuse "the private edge beside a tunnel fails" "installation.privateEdge takes no installation.tunnel" \
  "${private_edge[@]}" --set installation.tunnel.id="$tunnel_id"
refuse "the private edge with custom hostnames fails" "installation.privateEdge takes no installation.previews.customHostnames" \
  "${private_edge[@]}" --set installation.previews.customHostnames=true
: >"$out/private-edge-refusals.log"
refuse "the private edge with the platform's Cloudflare token fails" "installation.privateEdge takes no platformTokens.cloudflareApiToken" \
  "${private_edge[@]}" --set-file "platformTokens.cloudflareApiToken=$out/ci-cloudflare-token"
cat "$out/refuse.log" >>"$out/private-edge-refusals.log"
refuse "the private edge with the domain's Cloudflare token fails" "installation.privateEdge takes no platformTokens.cloudflareDomainApiToken" \
  "${private_edge[@]}" --set-file "platformTokens.cloudflareDomainApiToken=$out/ci-cloudflare-domain-token"
cat "$out/refuse.log" >>"$out/private-edge-refusals.log"
refuse "the private edge with a tunnel's credentials fails" "installation.privateEdge takes no platformTokens.cloudflareTunnelCredentials" \
  "${private_edge[@]}" "${tunnel_credentials[@]}"
cat "$out/refuse.log" >>"$out/private-edge-refusals.log"
refuse "the private edge on an install's values that carry the Cloudflare token fails" \
  "installation.privateEdge takes no platformTokens.cloudflareApiToken" "${install[@]}" --set installation.privateEdge=true
cat "$out/refuse.log" >>"$out/private-edge-refusals.log"
if [ -s "$out/private-edge-refusals.log" ] &&
   ! grep -q 'ci-cloudflare-token\|ci-cloudflare-domain-token\|ci-tunnel-secret\|ci-account' "$out/private-edge-refusals.log"; then
  ok "a refused Cloudflare credential is never printed"
else bad "a refused Cloudflare credential is printed, or nothing was refused"; fi

# Edge nodes (edgeNodes, infrared-docs-internal ADR 0112): off by default, no
# variable and no right. On, the operator's switch, the namespace, the
# project, the subnetwork and the service account, the image, the login
# server, the zones, the key command and the registry for nodes only when set; a ClusterRole on
# EdgeNodes; and a Role in the edge nodes' namespace alone on
# ComputeInstances, with delete, and to read Secrets. On without where and as
# whom nodes are built fails, and so does a registry for nodes without the
# install's own registry, read by identity alone, in the stores' org layout
# (workspace TODO 1526: in the flat one a node may read none of its images).
step "edge nodes"
edge_on=(--set edgeNodes.enabled=true --set edgeNodes.project=darkshift-preprod
  --set edgeNodes.subnetwork=edge-nodes-us-central1 --set edgeNodes.serviceAccount=edge-node@darkshift-preprod.iam.gserviceaccount.com)
edge_registry=(--set registry.address=10.43.0.50:5000 --set tenancy.registryPulls.enabled=true --set stores.enabled=true
  --set stores.orgLayout.enabled=true --set edgeNodes.registry=registry.example.com)
helm template infrared "$chart" -n infrared "${edge_on[@]}" >"$out/edge-nodes.yaml"
helm template infrared "$chart" -n infrared "${edge_on[@]}" --set edgeNodes.namespace=edge-factory \
  --set edgeNodes.image=edge-node-rke2-v1-37-3-rke2r1-20261214-1 --set edgeNodes.tailnetLoginServer=https://headscale.example.com/ \
  --set 'edgeNodes.zones={us-central1-a,us-central1-f}' --set 'edgeNodes.tailnetKeyCommand=mint-edge-key --tag tag:edge-node' \
  >"$out/edge-nodes-full.yaml"
helm template infrared "$chart" -n infrared "${edge_on[@]}" "${edge_registry[@]}" >"$out/edge-nodes-registry.yaml"
envs edge-nodes
envs edge-nodes-full
envs edge-nodes-registry
if helm lint --strict "$chart" "${edge_on[@]}" >"$out/lint.log" 2>&1; then ok "lint with edge nodes on"
else cat "$out/lint.log"; bad "lint with edge nodes on"; fi
if helm lint --strict "$chart" "${edge_on[@]}" "${edge_registry[@]}" >"$out/lint.log" 2>&1; then ok "lint with a registry for edge nodes"
else cat "$out/lint.log"; bad "lint with a registry for edge nodes"; fi
check defaults.env "no edge nodes by default: no variable" '^INFRARED_EDGE_NODES' 0
check defaults.yaml "no edge nodes by default: no right" '^  name: infrared-operator-edge-nodes$' 0
if [[ "$(grep -E '^INFRARED_EDGE_NODES' "$out/edge-nodes.env")" == 'INFRARED_EDGE_NODES="true"
INFRARED_EDGE_NODES_NAMESPACE="edge-nodes"
INFRARED_EDGE_NODES_PROJECT="darkshift-preprod"
INFRARED_EDGE_NODES_SUBNETWORK="edge-nodes-us-central1"
INFRARED_EDGE_NODES_SERVICE_ACCOUNT="edge-node@darkshift-preprod.iam.gserviceaccount.com"' ]]; then
  ok "edgeNodes.enabled hands on the switch, the namespace, the project, the subnetwork and the service account, and no image or login server unless set"
else bad "edgeNodes.enabled hands on: $(grep -E '^INFRARED_EDGE_NODES' "$out/edge-nodes.env" | tr '\n' ' ')"; fi
has edge-nodes-full.env "edgeNodes.namespace is handed on" 'INFRARED_EDGE_NODES_NAMESPACE="edge-factory"'
has edge-nodes-full.env "edgeNodes.image is handed on" 'INFRARED_EDGE_NODES_IMAGE="edge-node-rke2-v1-37-3-rke2r1-20261214-1"'
has edge-nodes-full.env "edgeNodes.tailnetLoginServer is handed on, its trailing slash trimmed" \
  'INFRARED_EDGE_NODES_TAILNET_LOGIN_SERVER="https://headscale.example.com"'
# The zones a node may be built in (edgeNodes.zones, workspace TODO 1074),
# comma-joined, which the operator offers on the Installation's status.
has edge-nodes-full.env "edgeNodes.zones is handed on, comma-joined" 'INFRARED_EDGE_NODES_ZONES="us-central1-a,us-central1-f"'
# The command a platform admin runs to mint a node's tailnet key (edgeNodes.tailnetKeyCommand, workspace TODO 1074):
# handed on as it is, and only beside a login server.
has edge-nodes-full.env "edgeNodes.tailnetKeyCommand is handed on" 'INFRARED_EDGE_NODES_TAILNET_KEY_COMMAND="mint-edge-key --tag tag:edge-node"'
check edge-nodes.yaml "edgeNodes.enabled: on the operator alone" '^ +- name: INFRARED_EDGE_NODES$' 1
# Each node's read-only registry login (edgeNodes.registry, workspace TODO
# 1044): handed on alone; the operator writes the login, so no object is new.
has edge-nodes-registry.env "edgeNodes.registry is handed on" 'INFRARED_EDGE_NODES_REGISTRY="registry.example.com"'
check edge-nodes-registry.yaml "edgeNodes.registry: on the operator alone" '^ +- name: INFRARED_EDGE_NODES_REGISTRY$' 1
check edge-nodes-full.yaml "no registry for edge nodes unless set" '^ +- name: INFRARED_EDGE_NODES_REGISTRY$' 0
edge_rules() { # edge_rules <render> <kind>: the rules of infrared-operator-edge-nodes of that kind, one per line
  yq -N -r "select(.kind == \"$2\" and .metadata.name == \"infrared-operator-edge-nodes\") | .rules[] |
    (.apiGroups[0] + \"/\" + .resources[0] + \": \" + (.verbs | join(\",\")))" "$out/$1.yaml"; }
if [[ "$(edge_rules edge-nodes ClusterRole)" == "infrared.darkshift.io/edgenodes: get,list,watch,update,patch
infrared.darkshift.io/edgenodes/status: get,update,patch
infrared.darkshift.io/edgenodes/finalizers: update" ]]; then ok "edge nodes: the operator's rights on EdgeNodes, across the cluster"
else bad "edge nodes: the ClusterRole's rules are $(edge_rules edge-nodes ClusterRole | tr '\n' ' ')"; fi
if [[ "$(edge_rules edge-nodes Role)" == "compute.cnrm.cloud.google.com/computeinstances: get,list,watch,create,update,patch,delete
/secrets: get,delete" ]]; then ok "edge nodes: ComputeInstances, with delete, and Secrets to read and to delete a used tailnet key, in the edge nodes' namespace"
else bad "edge nodes: the Role's rules are $(edge_rules edge-nodes Role | tr '\n' ' ')"; fi
for pair in edge-nodes:edge-nodes edge-nodes-full:edge-factory; do
  render="${pair%%:*}" ns="${pair##*:}"
  got="$(yq -N -r 'select((.kind == "Role" or .kind == "RoleBinding") and .metadata.name == "infrared-operator-edge-nodes") | .metadata.namespace' \
    "$out/$render.yaml" | sort -u)"
  if [[ "$got" == "$ns" ]]; then ok "$render: the Role and its binding are in $ns alone"
  else bad "$render: the Role and its binding are in '$got', not $ns"; fi
done
edge_subjects="$(yq -N -r 'select((.kind == "ClusterRoleBinding" or .kind == "RoleBinding") and .metadata.name == "infrared-operator-edge-nodes") |
  .subjects[0] | .kind + " " + .namespace + "/" + .name' "$out/edge-nodes.yaml" | sort -u)"
if [[ "$edge_subjects" == "ServiceAccount infrared/infrared-operator" ]]; then ok "edge nodes: both bindings bind the operator's ServiceAccount"
else bad "edge nodes: the bindings bind '$edge_subjects'"; fi
check edge-nodes.yaml "edge nodes: the chart makes no namespace for them, which Config Connector's setup owns" '^kind: Namespace$' \
  "$(grep -cE '^kind: Namespace$' "$out/defaults.yaml" || true)"
if [[ "$(crd_at edgenodes '.properties.spec.properties.zone.pattern')" == '"^[a-z]+-[a-z]+[0-9]+-[a-z]$"' ]]; then
  ok "the EdgeNode CRD, from the operator that reads it"
else bad "the EdgeNode CRD lacks spec.zone (run hack/sync-operator.sh)"; fi
# What the install offers for edge nodes (workspace TODO 1074; infrared-operator
# api/v0.190.0): without it the API server drops the operator's status.edgeNodes.
if [[ "$(crd_at installations '.properties.status.properties.edgeNodes.properties.zones.type')" == '"array"' ]]; then
  ok "the Installation CRD carries the install's offer for edge nodes, from the operator that writes it"
else bad "the Installation CRD lacks status.edgeNodes (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at installations '.properties.status.properties.edgeNodes.properties.tailnetKeyCommand.type')" == '"string"' ]]; then
  ok "the Installation CRD carries the install's command for minting a node's tailnet key (infrared-operator api/v0.191.0)"
else bad "the Installation CRD lacks status.edgeNodes.tailnetKeyCommand (run hack/sync-operator.sh)"; fi
# The node's report (workspace TODO 1074; infrared-operator api/v0.195.0): without it the API server drops what
# infrared-api writes, and the operator's copy of the VM's instance ID.
if [[ "$(crd_at edgenodes '.properties.status.properties.report.properties.at.type')" == '"string"' ]]; then
  ok "the EdgeNode CRD carries the node's report and its VM's instance ID, from the operator that keeps them"
else bad "the EdgeNode CRD lacks status.report (run hack/sync-operator.sh)"; fi
# A node's Cluster, which pulls (workspace TODO 1074, slice 5; infrared-operator api/v0.196.0): without the field the
# API server drops it, and the operator's Cluster for a node reads as one Infrared must reach.
if [[ "$(crd_at clusters '.properties.spec.properties.connection.properties.pull.type')" == '"boolean"' ]]; then
  ok "the Cluster CRD carries connection.pull, a cluster Infrared never reaches, from the operator that writes it"
else bad "the Cluster CRD lacks spec.connection.pull (run hack/sync-operator.sh)"; fi
# Releases reach a zone on an edge node (workspace TODO 1074, slice 6; infrared-operator api/v0.197.0): the node's
# index on the EdgeNode's status, which the operator writes; without it the API server drops it.
if [[ "$(crd_at edgenodes '.properties.status.properties.index.properties.digest.type')" == '"string"' ]]; then
  ok "the EdgeNode CRD carries the node's index, from the operator that writes it"
else bad "the EdgeNode CRD lacks status.index (run hack/sync-operator.sh)"; fi
refuse "edgeNodes.enabled without the project, the subnetwork and the service account fails" \
  "edgeNodes.enabled needs edgeNodes.project, edgeNodes.subnetwork and edgeNodes.serviceAccount" --set edgeNodes.enabled=true
refuse "edgeNodes.enabled without the service account fails" "edgeNodes.enabled needs" "${edge_on[@]}" --set edgeNodes.serviceAccount=
refuse "an edge nodes' namespace that is no DNS label fails" "at '/edgeNodes/namespace'" --set edgeNodes.namespace=Edge_Nodes
refuse "an image by its path, not its exact name, fails" "at '/edgeNodes/image'" \
  --set edgeNodes.image=projects/darkshift-preprod/global/images/family/edge-node-rke2
refuse "a service account that is not Google's fails" "at '/edgeNodes/serviceAccount'" --set edgeNodes.serviceAccount=someone@example.com
refuse "a login server with no scheme fails" "at '/edgeNodes/tailnetLoginServer'" --set edgeNodes.tailnetLoginServer=headscale.example.com
refuse "a command to mint tailnet keys without a login server fails" "edgeNodes.tailnetKeyCommand needs edgeNodes.tailnetLoginServer" \
  "${edge_on[@]}" --set edgeNodes.tailnetKeyCommand=mint-edge-key
refuse "a zone for edge nodes that is a region, not a zone, fails" "at '/edgeNodes/zones/0'" --set 'edgeNodes.zones={us-central1}'
refuse "a zone for edge nodes named twice fails" "at '/edgeNodes/zones'" --set 'edgeNodes.zones={us-central1-a,us-central1-a}'
refuse "a key of edgeNodes the operator does not read fails" "at '/edgeNodes'" --set edgeNodes.region=us-central1
refuse "edgeNodes.registry without the install's own registry fails" "edgeNodes.registry needs registry.address" \
  "${edge_on[@]}" "${edge_registry[@]}" --set registry.address=
refuse "edgeNodes.registry where the registry reads for anyone fails" "edgeNodes.registry needs tenancy.registryPulls.enabled" \
  "${edge_on[@]}" "${edge_registry[@]}" --set tenancy.registryPulls.enabled=false
refuse "edgeNodes.registry in the stores' flat layout fails" "edgeNodes.registry needs stores.enabled and stores.orgLayout.enabled" \
  "${edge_on[@]}" "${edge_registry[@]}" --set stores.orgLayout.enabled=false
refuse "edgeNodes.registry without the stores fails" "edgeNodes.registry needs stores.enabled and stores.orgLayout.enabled" \
  "${edge_on[@]}" "${edge_registry[@]}" --set stores.enabled=false
refuse "a registry for edge nodes with a scheme fails" "at '/edgeNodes/registry'" --set edgeNodes.registry=https://registry.example.com
refuse "a registry for edge nodes with a path fails" "at '/edgeNodes/registry'" --set edgeNodes.registry=registry.example.com/v2

# Cluster targets (edgeNodes.gke, infrared-docs-internal ADR 0129, workspace
# TODO 1388): off by default and with edge nodes on, no variable. On, the
# switch, the template's tag and the bootstrap by digest, and the install's own
# inputs as one JSON object only when set, on the operator alone, and no right
# beside the edge nodes' (the operator builds through the org's cloud account,
# as for any org's Cluster). On without edge nodes, a registry and a login
# server for nodes, the tag or the bundle fails; so do a tag that is no
# release's, a bundle by tag alone and an input that is not a string.
step "edge nodes: cluster targets"
edge_gke=(--set edgeNodes.tailnetLoginServer=https://headscale.example.com --set edgeNodes.gke=true
  --set edgeNodes.gkeTemplateVersion=v0.29.0
  --set edgeNodes.gkeBundle=us-central1-docker.pkg.dev/darkshift-edge-nodes/edge/bootstrap:v1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef)
helm template infrared "$chart" -n infrared "${edge_on[@]}" "${edge_registry[@]}" "${edge_gke[@]}" >"$out/edge-nodes-gke.yaml"
helm template infrared "$chart" -n infrared "${edge_on[@]}" "${edge_registry[@]}" "${edge_gke[@]}" \
  --set edgeNodes.gkeVariables.release_channel=STABLE \
  --set-string edgeNodes.gkeVariables.extra=false >"$out/edge-nodes-gke-vars.yaml"
envs edge-nodes-gke
envs edge-nodes-gke-vars
if helm lint --strict "$chart" "${edge_on[@]}" "${edge_registry[@]}" "${edge_gke[@]}" >"$out/lint.log" 2>&1; then ok "lint with cluster targets on"
else cat "$out/lint.log"; bad "lint with cluster targets on"; fi
check edge-nodes-registry.env "no cluster targets with edge nodes on unless set: no variable" '^INFRARED_EDGE_NODES_GKE' 0
if [[ "$(grep -E '^INFRARED_EDGE_NODES_GKE' "$out/edge-nodes-gke.env")" == 'INFRARED_EDGE_NODES_GKE="true"
INFRARED_EDGE_NODES_GKE_TEMPLATE_VERSION="v0.29.0"
INFRARED_EDGE_NODES_GKE_BUNDLE="us-central1-docker.pkg.dev/darkshift-edge-nodes/edge/bootstrap:v1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"' ]]; then
  ok "edgeNodes.gke hands on the switch, the template's tag and the bootstrap, and no inputs unless set"
else bad "edgeNodes.gke hands on: $(grep -E '^INFRARED_EDGE_NODES_GKE' "$out/edge-nodes-gke.env" | tr '\n' ' ')"; fi
has edge-nodes-gke-vars.env "edgeNodes.gkeVariables is handed on as one JSON object of strings" \
  'INFRARED_EDGE_NODES_GKE_VARIABLES="{\"extra\":\"false\",\"release_channel\":\"STABLE\"}"'
check edge-nodes-gke.yaml "edgeNodes.gke: on the operator alone" '^ +- name: INFRARED_EDGE_NODES_GKE$' 1
if [[ "$(edge_rules edge-nodes-gke Role)" == "$(edge_rules edge-nodes-registry Role)" &&
      "$(edge_rules edge-nodes-gke ClusterRole)" == "$(edge_rules edge-nodes-registry ClusterRole)" ]]; then
  ok "edgeNodes.gke adds no right to the edge nodes'"
else bad "edgeNodes.gke changes the edge nodes' rights"; fi
refuse "edgeNodes.gke without edge nodes fails" "edgeNodes.gke needs edgeNodes.enabled" "${edge_gke[@]}"
refuse "edgeNodes.gke without a registry for nodes fails" "edgeNodes.gke needs edgeNodes.registry and edgeNodes.tailnetLoginServer" \
  "${edge_on[@]}" "${edge_gke[@]}"
refuse "edgeNodes.gke without a login server fails" "edgeNodes.gke needs edgeNodes.registry and edgeNodes.tailnetLoginServer" \
  "${edge_on[@]}" "${edge_registry[@]}" "${edge_gke[@]}" --set edgeNodes.tailnetLoginServer=
refuse "edgeNodes.gke without the template's tag fails" "edgeNodes.gke needs edgeNodes.gkeTemplateVersion and edgeNodes.gkeBundle" \
  "${edge_on[@]}" "${edge_registry[@]}" "${edge_gke[@]}" --set edgeNodes.gkeTemplateVersion=
refuse "edgeNodes.gke without the bootstrap fails" "edgeNodes.gke needs edgeNodes.gkeTemplateVersion and edgeNodes.gkeBundle" \
  "${edge_on[@]}" "${edge_registry[@]}" "${edge_gke[@]}" --set edgeNodes.gkeBundle=
refuse "a template version that is no release's tag fails" "at '/edgeNodes/gkeTemplateVersion'" --set edgeNodes.gkeTemplateVersion=main
refuse "a bootstrap by tag alone fails" "at '/edgeNodes/gkeBundle'" \
  --set edgeNodes.gkeBundle=us-central1-docker.pkg.dev/darkshift-edge-nodes/edge/bootstrap:v1
refuse "an input for cluster targets that is not a string fails" "at '/edgeNodes/gkeVariables/extra'" \
  --set edgeNodes.gkeVariables.extra=false
refuse "an input for cluster targets that is no OpenTofu name fails" "invalid propertyName 'bad name'" \
  --set 'edgeNodes.gkeVariables.bad\ name=x'

# Blocking an attacking address (addressBlocks, infrared-docs-internal ADR
# 0133): off by default, no variable and no right, whatever else is set. On,
# the switch, the account and the never-block list on the operator and the API,
# where the Cloudflare token is on the operator alone, and a ClusterRole on
# AddressBlocks, with delete, bound to the operator's ServiceAccount; nothing
# else of the render changes. The API needs no right for it: it already writes
# every Infrared kind, and reads the release namespace's Secrets, the alert
# webhook's infrared-security-alert-webhook among them (asserted under
# "identity"). On without the account fails, and so does a setting the operator
# would stop at start on.
step "addresses blocked at Cloudflare (addressBlocks; infrared-docs-internal ADR 0133, workspace TODO 1410)"
blocks_account=0123456789abcdef0123456789abcdef
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" >"$out/address-blocks-off.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" -f "$chart/ci/address-blocks-values.yaml" \
  --set addressBlocks.enabled=false >"$out/address-blocks-off-set.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" -f "$chart/ci/address-blocks-values.yaml" >"$out/address-blocks.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" --set addressBlocks.enabled=true \
  --set-string "addressBlocks.cloudflare.accountID=$blocks_account" --set addressBlocks.cloudflare.tokenSecret=ci-cloudflare \
  --set addressBlocks.cloudflare.tokenKey=ci.token >"$out/address-blocks-bare.yaml"
check defaults.yaml "no address is blocked by default: no variable and no right" 'INFRARED_ADDRESS_BLOCKS|-address-blocks$' 0
if cmp -s "$out/address-blocks-off.yaml" "$out/address-blocks-off-set.yaml"; then ok "addressBlocks off renders nothing, whatever else is set"
else bad "addressBlocks off renders: $(added address-blocks-off address-blocks-off-set | tr '\n' ' ')"; fi
# block_vars <render> <Deployment>: its variables for address blocks, in order.
block_vars() { yq -N -r "select(.kind == \"Deployment\" and .metadata.name == \"$2\") | .spec.template.spec.containers[0].env[]
  | select(.name | test(\"^INFRARED_ADDRESS_BLOCKS\")) | .name + \"=\" + .value" "$out/$1.yaml"; }
blocks_never='INFRARED_ADDRESS_BLOCKS_NEVER_BLOCK=[{"cidr":"198.51.100.0/24","kind":"team","name":"the office"},{"cidr":"2001:db8:1::/48","name":"the office'"'"'s IPv6"}]'
if [[ "$(block_vars address-blocks infrared-operator)" == "INFRARED_ADDRESS_BLOCKS=true
INFRARED_ADDRESS_BLOCKS_CLOUDFLARE_ACCOUNT=$blocks_account
INFRARED_ADDRESS_BLOCKS_TOKEN_SECRET=infrared-platform-tokens
INFRARED_ADDRESS_BLOCKS_TOKEN_KEY=cloudflare-address-blocks-token
$blocks_never" ]]; then ok "on, the operator gets the switch, the account, where the token is and the never-block list as JSON"
else bad "the operator's variables for address blocks are: $(block_vars address-blocks infrared-operator | tr '\n' ' ')"; fi
if [[ "$(block_vars address-blocks infrared-api)" == "INFRARED_ADDRESS_BLOCKS=true
INFRARED_ADDRESS_BLOCKS_CLOUDFLARE_ACCOUNT=$blocks_account
$blocks_never" ]]; then ok "on, the API gets the same but where the token is"
else bad "the API's variables for address blocks are: $(block_vars address-blocks infrared-api | tr '\n' ' ')"; fi
if [[ "$(block_vars address-blocks-bare infrared-operator)" == "INFRARED_ADDRESS_BLOCKS=true
INFRARED_ADDRESS_BLOCKS_CLOUDFLARE_ACCOUNT=$blocks_account
INFRARED_ADDRESS_BLOCKS_TOKEN_SECRET=ci-cloudflare
INFRARED_ADDRESS_BLOCKS_TOKEN_KEY=ci.token" ]]; then ok "another Secret and key are handed on, and no never-block list unless set"
else bad "with another Secret the operator gets: $(block_vars address-blocks-bare infrared-operator | tr '\n' ' ')"; fi
if [[ "$(diff <(objects address-blocks-off) <(objects address-blocks) | grep '^[<>]')" == "> ClusterRole//infrared-operator-address-blocks
> ClusterRoleBinding//infrared-operator-address-blocks" ]]; then ok "on, a ClusterRole and its binding are the only new objects"
else bad "address blocks change the objects: $(diff <(objects address-blocks-off) <(objects address-blocks) | tr '\n' ' ')"; fi
if [[ "$(yq -N -r 'select(.kind == "ClusterRole" and .metadata.name == "infrared-operator-address-blocks") | .rules[] |
    (.apiGroups[0] + "/" + .resources[0] + ": " + (.verbs | join(",")))' "$out/address-blocks.yaml")" == "infrared.darkshift.io/addressblocks: get,list,watch,update,patch,delete
infrared.darkshift.io/addressblocks/status: get,update,patch
infrared.darkshift.io/addressblocks/finalizers: update" ]]; then ok "the operator's rights on AddressBlocks, with delete, and on nothing else"
else bad "the operator's rights for address blocks are: $(yq -N 'select(.kind == "ClusterRole" and .metadata.name == "infrared-operator-address-blocks") | .rules' "$out/address-blocks.yaml" | tr '\n' ' ')"; fi
if [[ "$(yq -N -r 'select(.kind == "ClusterRoleBinding" and .metadata.name == "infrared-operator-address-blocks") |
    .roleRef.kind + "/" + .roleRef.name + " to " + .subjects[0].kind + " " + .subjects[0].namespace + "/" + .subjects[0].name + ", " + (.subjects | length | tostring)' \
    "$out/address-blocks.yaml")" == "ClusterRole/infrared-operator-address-blocks to ServiceAccount infrared/infrared-operator, 1" ]]; then ok "bound to the operator's ServiceAccount alone"
else bad "the binding for address blocks binds otherwise"; fi
if [[ "$(crd_at addressblocks '.properties.spec.required')" == '["address","reason"]' ]] &&
   [[ "$(crd_at addressblocks '.properties.status.properties | keys | sort')" == '["blockedAt","conditions","endedAt","message","observedGeneration","phase","ruleID"]' ]]; then
  ok "the AddressBlock CRD, from the operator that reads it"
else bad "the AddressBlock CRD is missing or another operator's (run hack/sync-operator.sh)"; fi
blocks_on=(--set addressBlocks.enabled=true --set-string "addressBlocks.cloudflare.accountID=$blocks_account")
refuse "addressBlocks.enabled without the Cloudflare account fails" "addressBlocks.enabled needs addressBlocks.cloudflare.accountID" --set addressBlocks.enabled=true
refuse "a Cloudflare account by its name, not its id, fails" "at '/addressBlocks/cloudflare/accountID'" --set addressBlocks.cloudflare.accountID=darkshift
refuse "no Secret for the Cloudflare token fails" "at '/addressBlocks/cloudflare/tokenSecret'" "${blocks_on[@]}" --set addressBlocks.cloudflare.tokenSecret=
refuse "no key for the Cloudflare token fails" "at '/addressBlocks/cloudflare/tokenKey'" "${blocks_on[@]}" --set addressBlocks.cloudflare.tokenKey=
refuse "an address never blocked with nobody's name fails" "missing property 'name'" "${blocks_on[@]}" --set 'addressBlocks.neverBlock[0].cidr=198.51.100.0/24'
refuse "a host name on the never-block list fails" "at '/addressBlocks/neverBlock/0/cidr'" "${blocks_on[@]}" \
  --set 'addressBlocks.neverBlock[0].cidr=office.example.com,addressBlocks.neverBlock[0].name=the office'
refuse "a kind of never-blocked address nobody reads fails" "at '/addressBlocks/neverBlock/0/kind'" "${blocks_on[@]}" \
  --set 'addressBlocks.neverBlock[0].cidr=198.51.100.0/24,addressBlocks.neverBlock[0].name=the office,addressBlocks.neverBlock[0].kind=office'
refuse "the token itself as a value fails" "at '/addressBlocks/cloudflare'" "${blocks_on[@]}" --set addressBlocks.cloudflare.token=ci-token

# Managed workstations (managedWorkstations, workspace TODO 1571): off by
# default, no variable and no right. On, the switch on the operator alone, and a
# ClusterRole on Workstations and WorkstationPlaces, without delete, bound to the
# operator's ServiceAccount; nothing else of the render changes.
step "managed workstations (managedWorkstations; workspace TODO 1571)"
# The CRDs, from the operator that runs them (infrared-operator api/v0.225.0): without these
# fields the API server would drop how a place is laid out, and which retry of a move was done.
if [[ "$(crd_at workstationplaces '.properties.spec.properties.kubeVirt.type')" == '"object"' ]]; then
  ok "the WorkstationPlace CRD has spec.kubeVirt"
else bad "the WorkstationPlace CRD lacks spec.kubeVirt (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at workstations '.properties.status.properties.managed.properties.retriedMove.type')" == '"string"' ]]; then
  ok "the Workstation CRD has status.managed.retriedMove"
else bad "the Workstation CRD lacks status.managed.retriedMove (run hack/sync-operator.sh)"; fi
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" >"$out/managed-workstations-off.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" --set managedWorkstations.enabled=true >"$out/managed-workstations.yaml"
if helm lint --strict "$chart" --set managedWorkstations.enabled=true >"$out/lint.log" 2>&1; then ok "lint with managed workstations on"
else cat "$out/lint.log"; bad "lint with managed workstations on"; fi
check defaults.yaml "no managed workstations by default: no variable and no right" 'INFRARED_MANAGED_WORKSTATIONS|-managed-workstations$' 0
check managed-workstations.yaml "managedWorkstations.enabled: one variable, on one Deployment" '^ +- name: INFRARED_MANAGED_WORKSTATIONS$' 1
if [[ "$(openv managed-workstations INFRARED_MANAGED_WORKSTATIONS)" == true ]]; then ok "and that is the operator's"
else bad "the operator gets INFRARED_MANAGED_WORKSTATIONS '$(openv managed-workstations INFRARED_MANAGED_WORKSTATIONS)'"; fi
if [[ "$(diff <(objects managed-workstations-off) <(objects managed-workstations) | grep '^[<>]')" == "> ClusterRole//infrared-operator-managed-workstations
> ClusterRoleBinding//infrared-operator-managed-workstations" ]]; then ok "on, a ClusterRole and its binding are the only new objects"
else bad "managed workstations change the objects: $(diff <(objects managed-workstations-off) <(objects managed-workstations) | tr '\n' ' ')"; fi
if [[ "$(yq -N -r 'select(.kind == "ClusterRole" and .metadata.name == "infrared-operator-managed-workstations") | .rules[] |
    ((.apiGroups | join(",")) + "/" + (.resources | join(",")) + ": " + (.verbs | join(",")))' "$out/managed-workstations.yaml")" == "infrared.darkshift.io/workstations: get,list,watch,patch
infrared.darkshift.io/workstationplaces: get,list,watch
infrared.darkshift.io/workstations/status,workstationplaces/status: patch" ]]; then ok "the operator reads both kinds, patches the first and the status of both, and deletes neither"
else bad "the operator's rights for managed workstations are: $(yq -N 'select(.kind == "ClusterRole" and .metadata.name == "infrared-operator-managed-workstations") | .rules' "$out/managed-workstations.yaml" | tr '\n' ' ')"; fi
if [[ "$(yq -N -r 'select(.kind == "ClusterRoleBinding" and .metadata.name == "infrared-operator-managed-workstations") |
    .roleRef.kind + "/" + .roleRef.name + " to " + .subjects[0].kind + " " + .subjects[0].namespace + "/" + .subjects[0].name + ", " + (.subjects | length | tostring)' \
    "$out/managed-workstations.yaml")" == "ClusterRole/infrared-operator-managed-workstations to ServiceAccount infrared/infrared-operator, 1" ]]; then ok "bound to the operator's ServiceAccount alone"
else bad "the binding for managed workstations binds otherwise"; fi
refuse "a setting of managed workstations the chart does not read fails" "at '/managedWorkstations'" --set managedWorkstations.enable=true
refuse "managedWorkstations.enabled that is no bool fails" "at '/managedWorkstations/enabled'" --set-string managedWorkstations.enabled=true

step "the approvals role (operator.agentGate; infrared-docs-internal ADR 0115, workspace TODO 1027)"
# The CRDs, from the operator that reads them (infrared-operator api/v0.183.0): without these
# fields the API server would drop what the catalog, the API and the operator write. The agent
# gate's variable is asserted beside the operator's other switches, under "assertions".
if [[ "$(crd_at agentworkflows '.properties.spec.properties.optIn.type')" == '"boolean"' ]]; then
  ok "the AgentWorkflow CRD has spec.optIn, a bool"
else bad "the AgentWorkflow CRD lacks spec.optIn (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at products '.properties.spec.properties.optInWorkflows.type')" == '"array"' ]] &&
   [[ "$(crd_at products '.properties.spec.properties.optInWorkflows["x-kubernetes-list-type"]')" == '"set"' ]]; then
  ok "the Product CRD has spec.optInWorkflows, a set"
else bad "the Product CRD lacks spec.optInWorkflows as a set (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at agentworkflows '.properties.spec.properties.steps.items.properties.agent.type')" == '"string"' ]] &&
   [[ "$(crd_at agentworkflows '.properties.spec.properties.steps.items.properties.mode.enum | any_c(. == "approve")')" == true ]]; then
  ok "the AgentWorkflow CRD has a step's agent and mode approve"
else bad "the AgentWorkflow CRD lacks a step's agent or mode approve (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at agentworkflowruns '.properties.status.properties.steps.items.properties.commit.type')" == '"string"' ]] &&
   [[ "$(crd_at agentworkflowruns '.properties.status.properties.steps.items.properties.rounds.items.properties.commit.type')" == '"string"' ]]; then
  ok "the AgentWorkflowRun CRD has the commit a step judged, and each of its rounds'"
else bad "the AgentWorkflowRun CRD lacks status.steps[].commit or its rounds' (run hack/sync-operator.sh)"; fi
if [[ "$(crd_at agentworkflowruns '.properties.status.properties.pushRounds.type')" == '"integer"' ]]; then
  ok "the AgentWorkflowRun CRD has status.pushRounds"
else bad "the AgentWorkflowRun CRD lacks status.pushRounds (run hack/sync-operator.sh)"; fi

step "the pass without review (operator.approveWithoutReview; workspace TODO 1200)"
# The CRD, from the operator that reads it (infrared-operator #296): without the field the API
# server would drop a Product's spec.approveWithoutReview, and its rule refuses it on the platform
# Product. The operator's variable is asserted beside its other switches, under "assertions".
if [[ "$(crd_at products '.properties.spec.properties.approveWithoutReview.enum')" == '["agents","all"]' ]] &&
   [[ "$(crd_at products '[.properties.spec["x-kubernetes-validations"][].message] | any_c(. == "the platform Product (kind platform, or a zone whose target is controlPlane) takes no approveWithoutReview: its work gate always waits for a person")')" == true ]]; then
  ok "the Product CRD has spec.approveWithoutReview, agents or all, which the platform Product refuses"
else bad "the Product CRD lacks spec.approveWithoutReview or its rule (run hack/sync-operator.sh)"; fi

step "the agent's own image (agent.image; infrared-docs-internal docs/runner-sandbox-and-image-split.md, phase 2)"
# The agent's side of every agent step on an image of its own: the runner's
# kpack build released again as infrared-runner-agent, whose tag and digest
# the platform release pins at infrared-core.agent.image. The chart pins none,
# so every container runs runner.image until a release does; set, it reaches
# the operator as INFRARED_AGENT_IMAGE, shaped as the components' images are.
agent_digest=sha256:0000000000000000000000000000000000000000000000000000000000000071
agent_pin=(--set agent.image.tag=v0.2.1-rc.200 --set "agent.image.digest=$agent_digest")
app_version="$(awk '/^appVersion:/{print $2}' "$chart/Chart.yaml")"
if [[ -z "$(yq '.agent.image.tag + .agent.image.digest' "$chart/values.yaml")" ]]; then
  ok "the chart pins no agent image: every container runs runner.image until a platform release pins one"
else bad "values.yaml pins agent.image: every install would run the agent's side on it"; fi
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" >"$out/agent-image-off.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" "${agent_pin[@]}" >"$out/agent-image.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" --set "agent.image.digest=$agent_digest" >"$out/agent-image-digest.yaml"
helm template infrared "$chart" -n infrared "${fixed_secrets[@]}" --set agent.image.tag=v0.2.1-rc.200 >"$out/agent-image-tag.yaml"
check defaults.yaml "no INFRARED_AGENT_IMAGE by default" '^            - name: INFRARED_AGENT_IMAGE$' 0
if [[ "$(added agent-image-off agent-image)" == "INFRARED_AGENT_IMAGE=\"us-central1-docker.pkg.dev/darkshift-preprod/infrared/infrared-runner-agent:v0.2.1-rc.200@$agent_digest\"" ]]; then
  ok "agent.image's tag and digest add INFRARED_AGENT_IMAGE to the operator, and nothing else: INFRARED_RUNNER_IMAGE stays runner.image"
else bad "agent.image adds otherwise: $(added agent-image-off agent-image | tr '\n' ' ')"; fi
if [[ "$(openv agent-image-digest INFRARED_AGENT_IMAGE)" == "us-central1-docker.pkg.dev/darkshift-preprod/infrared/infrared-runner-agent:$app_version@$agent_digest" ]] \
  && [[ "$(openv agent-image-tag INFRARED_AGENT_IMAGE)" == us-central1-docker.pkg.dev/darkshift-preprod/infrared/infrared-runner-agent:v0.2.1-rc.200 ]]; then
  ok "a digest alone renders the agent's image at the chart's appVersion, a tag alone without a digest"
else bad "INFRARED_AGENT_IMAGE is '$(openv agent-image-digest INFRARED_AGENT_IMAGE)' from a digest alone, '$(openv agent-image-tag INFRARED_AGENT_IMAGE)' from a tag alone"; fi
if helm lint --strict "$chart" "${agent_pin[@]}" >"$out/lint.log" 2>&1; then ok "lint with the agent's own image"
else cat "$out/lint.log"; bad "lint with the agent's own image"; fi
# Another registry, as an install outside the cloud's default names every
# component's: the agent's image follows image.registry, and outside an
# umbrella the install's own pin is handed to the gitops template among the
# components' (INFRARED_IMAGES, agent), which writes it into the infrared
# Application, so Argo CD keeps it. Unset, as in ghcr.env, it is never handed.
# A tag that is the chart's appVersion is still a pin: unset is runner.image.
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" "${agent_pin[@]}" >"$out/agent-image-ghcr.yaml"
helm template infrared "$chart" -n infrared -f "$chart/ci/ghcr-values.yaml" --set "agent.image.tag=$app_version" >"$out/agent-image-ghcr-app.yaml"
envs agent-image-ghcr
envs agent-image-ghcr-app
has agent-image-ghcr.env "the agent's image is under image.registry, as the components' images are" \
  "INFRARED_AGENT_IMAGE=\"ghcr.io/darkshiftio/infrared-runner-agent:v0.2.1-rc.200@$agent_digest\""
ghcr_agent_pins='{\"agent\":{\"digest\":\"'"$agent_digest"'\",\"tag\":\"v0.2.1-rc.200\"},'"${ghcr_pins#\{}"
has agent-image-ghcr.env "an install's own agent pin handed to the operator among the components', as JSON" "INFRARED_IMAGES=\"$ghcr_agent_pins\""
if grep -qF -- "INFRARED_IMAGES=\"{\\\"agent\\\":{\\\"digest\\\":\\\"\\\",\\\"tag\\\":\\\"$app_version\\\"}," "$out/agent-image-ghcr-app.env" \
  && grep -qxF -- "INFRARED_AGENT_IMAGE=\"ghcr.io/darkshiftio/infrared-runner-agent:$app_version\"" "$out/agent-image-ghcr-app.env"; then
  ok "an agent image at the chart's appVersion is handed on too: unset is runner.image, not the appVersion"
else bad "an agent image at the chart's appVersion is not handed on: $(grep -E '^INFRARED_(IMAGES|AGENT_IMAGE)=' "$out/agent-image-ghcr-app.env" | tr '\n' ' ')"; fi
# The platform release pins agent.image as it pins the components' images: the
# platform Product's component agent (repo infrared-runner, buildImage
# infrared-runner, released as infrared-runner-agent, its values key its name)
# at infrared-core.agent.image.tag and .digest in the umbrella chart's values.
# An umbrella shaped as the operator scaffolds and releases it, wrapping this
# chart as packaged: its values pass the schema, the operator runs the agent's
# side on the release's pin, and no pin is handed on as an override.
umbrella_agent="$out/umbrella-agent"
rm -rf "$umbrella_agent"
mkdir -p "$umbrella_agent/charts"
helm package "$chart" -d "$umbrella_agent/charts" >/dev/null
cat >"$umbrella_agent/Chart.yaml" <<EOF
apiVersion: v2
name: infrared
type: application
version: 0.2.1-rc.200
appVersion: v0.2.1-rc.200
dependencies:
  - name: infrared-core
    version: $(awk '/^version:/{print $2}' "$chart/Chart.yaml")
    repository: oci://us-central1-docker.pkg.dev/darkshift-preprod/infrared/charts
EOF
cat >"$umbrella_agent/values.yaml" <<'EOF'
global:
  deployedChart:
    name: infrared
    version: 0.2.1-rc.200
    subchart: infrared-core
infrared-core:
  nameOverride: infrared
  runner:
    image:
      tag: v0.2.1-rc.200
      digest: sha256:0000000000000000000000000000000000000000000000000000000000000072
  agent:
    image:
      tag: v0.2.1-rc.200
      digest: sha256:0000000000000000000000000000000000000000000000000000000000000072
EOF
if helm template infrared "$umbrella_agent" -n infrared >"$out/umbrella-agent.yaml" 2>"$out/umbrella-agent.log" &&
  helm template infrared "$umbrella_agent" -n infrared --set infrared-core.image.registry=ghcr.io/darkshiftio \
    >"$out/umbrella-agent-ghcr.yaml" 2>>"$out/umbrella-agent.log"; then
  ok "the umbrella's values with agent.image's pin, as the platform release writes them, pass the schema"
  if [[ "$(openv umbrella-agent INFRARED_AGENT_IMAGE)" == us-central1-docker.pkg.dev/darkshift-preprod/infrared/infrared-runner-agent:v0.2.1-rc.200@sha256:0000000000000000000000000000000000000000000000000000000000000072 ]] \
    && [[ "$(openv umbrella-agent INFRARED_RUNNER_IMAGE)" == us-central1-docker.pkg.dev/darkshift-preprod/infrared/infrared-runner:v0.2.1-rc.200@sha256:0000000000000000000000000000000000000000000000000000000000000072 ]]; then
    ok "under the umbrella the agent's side runs infrared-runner-agent, the runner's container infrared-runner, the one build by its digest"
  else bad "under the umbrella INFRARED_AGENT_IMAGE is '$(openv umbrella-agent INFRARED_AGENT_IMAGE)', INFRARED_RUNNER_IMAGE '$(openv umbrella-agent INFRARED_RUNNER_IMAGE)'"; fi
  if [[ "$(openv umbrella-agent-ghcr INFRARED_IMAGE_REGISTRY)" == ghcr.io/darkshiftio ]] && [[ -z "$(openv umbrella-agent-ghcr INFRARED_IMAGES)" ]]; then
    ok "under the umbrella, on another registry, the agent's pin is no override"
  else bad "under the umbrella INFRARED_IMAGES hands on '$(openv umbrella-agent-ghcr INFRARED_IMAGES)'"; fi
else cat "$out/umbrella-agent.log"; bad "the umbrella's values with agent.image's pin fail the render"; fi
refuse "an agent.image digest that is no sha256 fails" "at '/agent/image/digest'" --set agent.image.digest=v0.2.1-rc.200
refuse "an agent.image with no repository fails" "at '/agent/image/repository'" --set agent.image.repository=
refuse "a key of agent.image the chart does not read fails" "at '/agent/image'" --set agent.image.registry=ghcr.io/darkshiftio
refuse "a key of agent the chart does not read fails" "at '/agent'" --set agent.enabled=true

# --- Gitea's events (gitea.events.enabled, workspace TODO 244): a block of its own.
step "Gitea's events (gitea.events.enabled)"
# Off by default: no events listener, Service port, NetworkPolicy rule or
# operator URL, and Gitea keeps its defaults. On: all of them, at the port one
# helper holds, and the fence's rule only while the fence is on.
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" --set tenancy.networkPolicies.enabled=true \
  --set gitea.events.enabled=true >"$out/gitea-events.yaml"
helm template infrared "$chart" -n infrared "${install[@]}" "${gitea[@]}" --set gitea.events.enabled=true \
  >"$out/gitea-events-unfenced.yaml"
if helm lint --strict "$chart" "${install[@]}" "${gitea[@]}" --set tenancy.networkPolicies.enabled=true \
  --set gitea.events.enabled=true >"$out/lint.log" 2>&1; then
  ok "lint install with Gitea's events and the network fence"
else cat "$out/lint.log"; bad "lint install with Gitea's events and the network fence"; fi
# yqr <yq expression> <file>: yq's answer without the blank line it prints for
# each document that answers nothing.
yqr() { yq -N -r "$1" "$2" | grep -v '^[[:space:]]*$' || true; }
# apiq <render> <yq expression on the API's Deployment's container api>
apiq() {
  yqr "select(.kind == \"Deployment\" and .metadata.name == \"infrared-api\") | .spec.template.spec.containers[]
    | select(.name == \"api\") | $2" "$out/$1.yaml"
}
# giteaenv <render> <name>: that entry of Gitea's environment as NAME=value,
# once for all of Gitea's containers that carry it; nothing when none does.
giteaenv() {
  yqr "select(.kind == \"Deployment\" and .metadata.name == \"gitea\") | .spec.template.spec | ((.initContainers // [])[], .containers[])
    | .env[]? | select(.name == \"$2\") | .name + \"=\" + .value" "$out/$1.yaml" | sort -u
}
events_rule='select(.kind == "NetworkPolicy" and .metadata.name == "infrared-api") | .spec.ingress[]
  | select(.from[0].podSelector.matchLabels."app.kubernetes.io/name" == "gitea")'
for f in defaults gitea network-policies-gitea; do
  if [[ -z "$(apiq "$f" '.ports[] | select(.name == "events") | .name')" && -z "$(apiq "$f" '.env[] | select(.name == "INFRARED_EVENTS_ADDR") | .name')" &&
    -z "$(openv "$f" INFRARED_GITEA_EVENTS_URL)" && -z "$(yqr "$events_rule" "$out/$f.yaml")" &&
    -z "$(yqr 'select(.kind == "Service" and .metadata.name == "infrared-api") | .spec.ports[] | select(.name == "events") | .name' "$out/$f.yaml")" ]]; then
    ok "$f: no events listener, port, rule or operator URL while gitea.events.enabled is off"
  else bad "$f renders a part of Gitea's events while gitea.events.enabled is off"; fi
done
if [[ "$(giteaenv gitea GITEA__SECURITY__ALLOWED_HOST_LIST)" == GITEA__SECURITY__ALLOWED_HOST_LIST= &&
  "$(giteaenv gitea GITEA__WEBHOOK__DELIVER_TIMEOUT)" == GITEA__WEBHOOK__DELIVER_TIMEOUT=5 ]]; then
  ok "off, Gitea keeps its defaults: no allowed host, a delivery timeout of 5 seconds"
else bad "off, Gitea's allowed hosts are '$(giteaenv gitea GITEA__SECURITY__ALLOWED_HOST_LIST)' and its timeout '$(giteaenv gitea GITEA__WEBHOOK__DELIVER_TIMEOUT)'"; fi
if [[ "$(apiq gitea-events '.env[] | select(.name == "INFRARED_EVENTS_ADDR") | .value')" == :18091 &&
  "$(apiq gitea-events '.ports[] | select(.name == "events") | .containerPort')" == 18091 ]]; then
  ok "on, the API listens for Gitea's events on :18091, its container port events"
else bad "on, the API's events listener is not :18091 on the container port events"; fi
if [[ "$(yqr 'select(.kind == "Service" and .metadata.name == "infrared-api") | .spec.ports[] | select(.name == "events") | .port + "/" + .targetPort' "$out/gitea-events.yaml")" == 18091/events ]]; then
  ok "on, the Service infrared-api has the port events, 18091, to the target port events"
else bad "on, the Service infrared-api lacks the port events, 18091 to events"; fi
if [[ "$(openv gitea-events INFRARED_GITEA_EVENTS_URL)" == http://infrared-api.infrared.svc.cluster.local:18091 ]]; then
  ok "on, the operator tells Gitea to deliver to the API's Service on 18091"
else bad "on, INFRARED_GITEA_EVENTS_URL is '$(openv gitea-events INFRARED_GITEA_EVENTS_URL)'"; fi
if [[ "$(yqr "$events_rule"' | [.from[0].podSelector.matchLabels."app.kubernetes.io/instance", (.from | length), (.ports | length), .ports[0].protocol, .ports[0].port] | map(tostring) | join("/")' "$out/gitea-events.yaml")" == infrared/1/1/TCP/18091 ]]; then
  ok "on, with the fence, the API admits the release's Gitea pods on TCP 18091 alone"
else bad "on, the NetworkPolicy infrared-api's rule for Gitea is not its pods on TCP 18091 alone"; fi
if [[ -z "$(yqr 'select(.kind == "NetworkPolicy") | .metadata.name' "$out/gitea-events-unfenced.yaml")" ]]; then
  ok "on, without the fence, no NetworkPolicy"
else bad "on, without the fence, a NetworkPolicy is rendered"; fi
if [[ "$(giteaenv gitea-events GITEA__SECURITY__ALLOWED_HOST_LIST)" == GITEA__SECURITY__ALLOWED_HOST_LIST=private:18091 &&
  "$(giteaenv gitea-events GITEA__WEBHOOK__DELIVER_TIMEOUT)" == GITEA__WEBHOOK__DELIVER_TIMEOUT=15 ]]; then
  ok "on, Gitea may deliver to a private address on 18091 alone, and waits 15 seconds"
else bad "on, Gitea's allowed hosts are '$(giteaenv gitea-events GITEA__SECURITY__ALLOWED_HOST_LIST)' and its timeout '$(giteaenv gitea-events GITEA__WEBHOOK__DELIVER_TIMEOUT)'"; fi
check gitea-events.yaml "on, no deprecated [webhook] ALLOWED_HOST_LIST and no EGRESS_MODE" 'GITEA__WEBHOOK__ALLOWED_HOST_LIST|EGRESS_MODE' 0
refuse "Gitea's events without gitea.enabled fail" "gitea.events.enabled needs gitea.enabled" --set gitea.events.enabled=true
refuse "a key of gitea.events the chart does not read fails" "at '/gitea/events'" "${gitea[@]}" --set gitea.events.port=1
for f in gitea-events gitea-events-unfenced; do
  if kubeconform -strict -ignore-missing-schemas -summary "$out/$f.yaml"; then ok "kubeconform $f"
  else bad "kubeconform $f"; fi
done
# --- end of Gitea's events.

step "kubeconform"
for f in defaults role-images digests adopted other ecr extensions extensions-shared extensions-own ghcr install ghcr-adopted stores-adopted backup-key gitea gitea-adopted backups backups-nogitea backups-adopted backups-gcs restore restore-point restore-gcs code-index code-index-install registry-token registry-token-adopted aws aws-irsa aws-adopted cloud-gcp cloud-irsa cloud-ec2 cloud-web registry-creds sign-in sign-in-install identity gitea-oidc gitea-oidc-no-sign-in-url gitea-localred flags network-policies network-policies-gitea registry-pulls tenancy tenancy-bare runtime-class caps caps-minutes agent-reach support-chat support-chat-key storage-layout media-both media-object-store gcs-object-store gcs-object-store-restore media-unmounted actors actors-hosts actors-elastic metrics-door metrics-clients metrics-enforced metrics-clients-write metrics-clients-actors node-exporter-auth install-conformance install-conformance-ghcr umbrella-drill-on private-edge private-edge-adopted slot-groups edge-nodes edge-nodes-full edge-nodes-registry address-blocks valkey gitea-go-modules managed-workstations agent-image agent-image-ghcr umbrella-agent; do
  if kubeconform -strict -ignore-missing-schemas -summary "$out/$f.yaml"; then ok "kubeconform $f"
  else bad "kubeconform $f"; fi
done

echo
if (( fail )); then echo "verify: FAILED"; exit 1; fi
echo "verify: all checks passed"
