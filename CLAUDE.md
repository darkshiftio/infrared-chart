# infrared-chart

The Helm chart for Infrared (`charts/infrared`), published to
`oci://ghcr.io/darkshiftio/charts/infrared` on `v*` tags.

- Vocabulary, exactly: management cluster, workload cluster, cluster template,
  gitops repo, registry (`registry/clusters/<cluster>/`), app-of-apps,
  Application, AppProject, sync wave, Synced/Healthy, gitops catalog, zone,
  promotion, pin (`tag@sha256`), AgentRole/AgentWorkflow/AgentWorkflowRun.
  Never hub/spoke/persona/pipeline.
- `crds/` and the rules between the markers in
  `templates/operator/clusterrole.yaml` are generated from one infrared-operator
  commit, which `Chart.yaml` records as `infrared.darkshift.io/operator-commit`:
  run `hack/sync-operator.sh --ref <commit>`, never edit them by hand.
  `make verify` checks them against the recorded commit (`--check`) wherever a
  clone of infrared-operator beside this one holds it.
- Fixed contract with the API: Secrets `infrared-setup` (token),
  `infrared-session` (key), `infrared-api-tokens` (name -> hex sha256, and
  owner.<name> -> the admin it was minted for) in the release namespace;
  `infrared-platform-tokens` keys `google-client-id` and `google-client-secret`
  (Sign in with Google's client, read at use) and env `INFRARED_SIGN_IN_PASSWORD`
  (`signIn.password.enabled`). The API writes the ConfigMap `infrared-sign-in`
  itself; the chart never renders it. The chart renders the ConfigMap
  `infrared-flags` (`api.flags`, ADR 0058) always, by that fixed name, with
  `data: {}` when none is set; the API only reads it, by name, every 15
  seconds, so it is mounted nowhere and no Deployment carries its checksum. The UI Service is `{{ include "infrared.fullname" . }}`
  (`svc/infrared`), port 80 -> 8080.
- Billing (infrared-docs-internal ADR 0118): `billing.stripe.enabled` mounts the
  Secret `infrared-billing-stripe` (keys `api-key`, `webhook-secret`; made by a
  person or an ExternalSecret, never by a template) into the API, required, and
  renders `INFRARED_BILLING_*`: the two key files, the prices' lookup keys
  (`billing.stripe.prices.*`; the seat's is required and the render fails
  without it) and the plan's shape. No amount of money is ever a value here:
  the provider holds the prices. The API's rollout flag `billing` is set in
  `api.flags`, never here. Off, as by default, nothing is rendered.
  `billing.stripe.automaticTax` (true) renders `INFRARED_BILLING_AUTOMATIC_TAX`:
  Stripe Tax on every subscription and Checkout page. The webhook secret is the
  normal case: with it the API has no periodic pass, so the endpoint subscribes to
  every event the README's "Stripe's webhook endpoint" lists.
- The licence shop (infrared-docs-internal ADR 0119): `licenseShop.signingKey.existingSecret`
  mounts that Secret's key `signing-key` read-only into the API, required once named, as
  `INFRARED_LICENSE_SIGNING_KEY_FILE`; `billing.stripe.prices.licensePlatform` and
  `licenseSeat` render `INFRARED_BILLING_PRICE_LICENSE_*` beside billing's. The API's rollout
  flag `licenseShop` is set in `api.flags`, never here. Empty, nothing is mounted.
- ADR 0042, the API's side: env `INFRARED_DIRECTORY_SERVICE_ACCOUNT`,
  `INFRARED_DIRECTORY_API`, `INFRARED_DIRECTORY_INTERVAL`,
  `INFRARED_DIRECTORY_MAX_AGE` (`api.directory.*`), `INFRARED_CLIENT_ADDRESS_HEADER`
  (`api.clientAddressHeader`), `INFRARED_EDGE_PROOF_SECRET`
  (`api.clientAddressProof.enabled`, the name `<fullname>-edge-proof`, on the
  operator too, which needs the header: the render fails without it) and
  `INFRARED_GITEA_BROWSER_URL` (`gitea.browserURL`), each rendered only when
  set; never
  `INFRARED_DIRECTORY_BASE_URL` or `INFRARED_ALLOW_HTTP_CONNECTORS`, which are
  for tests. The API writes the Secret `infrared-git-connectors` (keys
  `<connector>.client-secret`) and the BreakGlass `root` itself, and the API
  and the operator the Secret `<fullname>-edge-proof` (key `credential`); no
  template renders it. No Secret holds
  the root user's password or its hash: no template names `infrared-admin`.
- ADR 0042's A13, the extension slot's Google identity (workspace TODO: the sales hire's
  access to Sales Hub): env `INFRARED_SLOT_GOOGLE_GROUPS` (`api.slotGoogleGroups`, the
  Workspace groups whose people the slot passes with `X-Infrared-User`, comma-joined, at
  most five, lower case) on the API alone, rendered only when set. Its rollout flag
  `slotGoogleIdentity` is infrared-api's, set in `api.flags` and never here. Each extension
  location reads both of the check's headers (`$ext_github`, `$ext_user`) and sends both
  (`X-Infrared-Github`, `X-Infrared-User`): an empty value sends no header and replaces
  the browser's own, and infrared-ui's `test/nginx/fixtures` are this ConfigMap's render.
- Agents' access (workspace TODO 1200): env `INFRARED_AGENT_GROUPS` (`api.agentGroups`, the
  Workspace groups whose people are agents, workstation identities that hold the agent grant
  alone, comma-joined, at most five, lower case) on the API alone, rendered only when set. Its
  rollout flag `agentAccess` is infrared-api's, set in `api.flags` and never here. The API's
  template refuses it while `api.directory.serviceAccount` is empty, as the API refuses to start.
- The router's sign-in (the owner, 2026-12-13: Google sign-in in front of every tool on
  the home's tailnet router): env `INFRARED_SIGN_IN_GATE_HOSTS` (`signInGate.hosts`, the
  install's own tools' host names, comma-joined, lower case) on the API alone, rendered
  only when listed. The router is darkshiftio/private-access, a route with `signIn`, never
  this chart. No rollout flag: the list is the switch, empty by default.
- ADR 0020 (its update of 2026-12-11), an extension's roles from Workspace groups: an
  entry of `ui.extensions` may list `roles`, each a role word and the groups that hold it.
  They render as the env `INFRARED_EXTENSION_ROLES` on the API alone, one JSON object of
  extension id to role word to group addresses (`infrared.uiExtensionRoles`), only when an
  extension lists one, and never into `/extensions.json`. An extension with roles gets a
  location `= /_ext_auth/<id>` that rewrites to `/_ext_auth?extension=<id>`, and its
  locations ask that one; an extension without asks `/_ext_auth`, as before. Every
  extension location reads `$ext_roles` from the check and sends `X-Infrared-Roles`,
  empty or not, so a browser's own never passes. The rollout flag `extensionRoles` is
  infrared-api's, set in `api.flags` and never here. infrared-ui's `test/nginx/fixtures`
  are this ConfigMap's render: run its `test/nginx/update-fixtures.sh` after a change here.
- ADR 0076, item 1, and ADR 0020 (its update of 2026-11-30), an extension in the simple
  view's rail: an entry of `ui.extensions` may set `simple: true`, which
  `/extensions.json` carries only when it is true, so infrared-ui's simple rail lists the
  extension while infrared-api's rollout flag `simpleViewExtensions` is on. The flag is the
  API's, set in `api.flags` and never here, so there is no chart value for it; nginx's
  snippets are the same with `simple` as without, and only the UI's checksum differs.
- The mail sender (`api.mail`, the API's invitations): env `INFRARED_SMTP_ADDR`,
  `INFRARED_SMTP_FROM`, `INFRARED_SMTP_USERNAME`, and `INFRARED_SMTP_PASSWORD_FILE` at
  `/var/run/infrared/mail/password` from `api.mail.passwordSecret`, rendered only
  when `addr` is set; `addr` without `from` fails the render.
- ADR 0053, Infrared as the OpenID Connect provider of the install's tools: env
  `INFRARED_OIDC` (`oidc.enabled`), `INFRARED_OIDC_GRAFANA_URL`
  (`oidc.grafanaURL`, a trailing slash trimmed) and `INFRARED_OIDC_ARGOCD_URL`
  (`oidc.argocdURL`, a trailing slash trimmed; workspace TODO 364) for the API
  and the operator, each rendered only when set; the operator never gets
  `INFRARED_GITEA_BROWSER_URL`. `oidc.mcpURL` (trailing slash trimmed) is
  `INFRARED_OIDC_MCP_URL` for the API alone, rendered when set, and
  `INFRARED_MCP_CODE_URL` for infrared-mcp, rendered only with `oidc.enabled`
  too. The API writes the Secrets `infrared-oidc-signing`,
  `infrared-oidc-gitea` (keys `key`, `secret`), `monitoring/infrared-oidc-grafana`
  and `argocd/infrared-oidc-argocd` (key `client-secret`, labelled
  `app.kubernetes.io/part-of: argocd`) itself; no template renders them. Gitea's sign-in is the ConfigMap
  `infrared-gitea-sign-in`, `gitea.gitea.additionalConfigFromEnvs` and the
  post-init step `configure-infrared-sign-in`, which never fails Gitea's start.
  `oidc.giteaAdminGroup` (default `platform-admin`) is that ConfigMap's key
  `ADMIN_GROUP` and the step's `--admin-group`: the claim value whose holders are
  Gitea's site admins, set at each sign-in; empty, Gitea changes no admin flag.
- Workspace TODO 668, the support chat (the API's rollout flag `supportChat`):
  env `INFRARED_SUPPORT_CHAT_BASE_URL` (`supportChat.baseUrl`, a trailing
  slash trimmed), `INFRARED_SUPPORT_CHAT_WEBSITE_TOKEN`,
  `INFRARED_SUPPORT_CHAT_INSTALL`, `INFRARED_SUPPORT_CHAT_ORGS`
  (`supportChat.orgs`, comma-separated) and
  `INFRARED_SUPPORT_CHAT_HMAC_KEY_FILE`
  (`/var/run/infrared/support-chat/hmac-key`, from the Secret
  `supportChat.hmacKeySecret.name`, key `.key`, mounted optional and never
  through a subPath) for the API alone, each rendered only when set. The
  install makes that Secret; no template renders it.
- ADR 0099, the network service: env `INFRARED_NETWORK_SERVICE`
  (`networkService.mode`: `loadBalancer`, `nodePort`, or empty) on the operator
  and the API, which says to each org whether the install has it, rendered only
  when set. The chart renders nothing else for it: the operator
  writes an org's Gateway, EnvoyProxy, routes, Services and NetworkPolicies
  when that org turns the service on, under the ClusterRole rules
  `hack/sync-operator.sh` copies (gateways, tcproutes, udproutes, envoyproxies).
- ADR 0066 D1, the network fence: env `INFRARED_NETWORK_POLICIES`
  (`tenancy.networkPolicies.enabled`) on the operator, rendered only when set,
  and `templates/networkpolicy.yaml` (`infrared-fence`, `infrared-api`,
  `infrared-zone-snapshot`) in the release namespace, rendered only then too.
  The API's policy names its callers by the chart's selector labels and the
  template's fixed names (`envoy-gateway-system`, `monitoring`); a new caller
  of the API is a new rule there.
- ADR 0066 D3, the registry by identity and the stores' own security: env
  `INFRARED_REGISTRY_PULLS` (`tenancy.registryPulls.enabled`) and
  `INFRARED_STORES_SECURITY` (`tenancy.storesSecurity.enabled`) on the
  operator, each rendered only when set. The chart renders nothing else for
  them: the operator writes each zone's `zot-pull`, and the gitops template
  closes Zot's reads and secures SeaweedFS.
- ADR 0066 D4, D5, D6 and D10, the rest of the tenancy: env
  `INFRARED_TENANT_PODS` (`tenancy.tenantPods`, JSON `{"placement": ...}`),
  `INFRARED_TENANT_QUOTAS` (`tenancy.quotas`, JSON `{"zones", "builds"}`),
  `INFRARED_ADMISSION_POLICIES`, `INFRARED_DENY_LOGGING`,
  `INFRARED_ARGOCD_RESTRICT_DEFAULT_PROJECT` and
  `INFRARED_ARGOCD_ORG_CLUSTER_MEMORY` (`tenancy.argoCD.orgClusterMemory`, a
  whole number of Gi) on the operator, each rendered only when set, and `INFRARED_ADMISSION_PLATFORM_NAMESPACES`
  (`tenancy.admissionPolicies.platformNamespaces`, JSON, the install's own
  platform namespaces Argo CD may make) only with the admission policies and
  a non-empty list. The operator parses the JSON strictly, so a key the schema
  takes is a key the operator reads. The chart renders nothing else for them:
  the operator writes the zones' blocks, the quotas and the admission
  policies, and the ClusterRole's rules come from `make sync-operator`.
  `runtimeClassName` in `builds.placement` and `runner.placement` is schema and
  a comment, never a default key, so `INFRARED_BUILD_PLACEMENT` and
  `INFRARED_AGENT_STEP_PLACEMENT` keep their bytes.
- Workspace TODO 473's caps: env `INFRARED_BUILD_CAPS` (`tenancy.buildCaps`,
  JSON `{"deadlineMinutes", "minutesPerOrgPerDay"}`) and
  `INFRARED_TENANT_STORAGE` (`tenancy.tenantStorage`, JSON `{"capGi",
  "minDiskGi"}`) on the operator, each rendered only when enabled. The
  operator refuses to start on a cap it cannot keep, so the schema refuses the
  same first: both build caps zero, or no `capGi`. The chart renders nothing
  else for them.
- Workspace TODO 1078, a build cache's limit: env `INFRARED_BUILD_CACHE_LIMIT`
  (`registry.buildCacheLimit`, a whole number of `Mi` or `Gi`) on the operator,
  rendered only when set; the render fails without `registry.address`. The
  operator refuses to start on a size it cannot read or one under 1Mi, so the
  schema takes nothing else. The chart renders nothing else for it.
- ADR 0066 D7 and workspace TODO 461, the operator's side: env
  `INFRARED_RUNNER_PERMISSIONS` (`runner.permissions`, `strict`),
  `INFRARED_RUNNER_EGRESS` (`runner.networkPolicy.egressByName`, JSON
  `{"hosts": [...]}`, which needs `runner.networkPolicy.enabled`: the render
  fails without it) and `INFRARED_MANAGEMENT_EGRESS`
  (`managementCluster.egressAddresses`, comma-separated), each rendered only
  when set. The operator writes the runners' FQDN network policies; the chart
  renders none.
- infrared-docs-internal ADR 0123, Dockerfile builds (infrared-operator #225):
  env `INFRARED_DOCKERFILE_BUILDS` (`operator.dockerfileBuilds`, compact JSON
  `{"enabled", "registries"}` and `"buildkitImage"`, `"craneImage"` only when
  set) on the operator, rendered only when enabled; enabled without
  `builds.placement.runtimeClassName` fails the render. The schema takes the
  images by digest alone, as the operator does. The chart renders nothing else
  for it: the operator makes each build's volume, pods, push credential and
  the NetworkPolicy `infrared-dockerfile-build` in the builds namespace, under
  the ClusterRole rules `make sync-operator` copies.
- The GitHub team sync's handed-over teams (infrared-docs-internal ADR 0042,
  workspace TODO 1361): env `INFRARED_TEAM_SYNC_ADOPT`
  (`operator.teamSync.adopt`, a compact JSON array of `{"org", "accessGroup",
  "forge", "owner", "team"}`) on the operator, rendered only when the list is
  not empty. The schema takes `forge` `github` alone and the names as the
  operator does; a team handed to two access groups, or an access group handed
  two teams on a forge, fails the render through a `fail`, as the operator
  stops at start on it. Empty, the sync adds
  people only to the teams it made, each for the access group its mark names.
  The chart renders nothing else for it: the operator records each change as an
  Event, under the ClusterRole's `events.k8s.io` rule it already had. No
  rollout flag: it is a security fix, and only an install's own values hand a
  team over.
- Agent steps' runner Jobs in a sandbox (the owner, 2026-12-19): env
  `INFRARED_RUNNER_SANDBOX` (`runner.sandbox`, JSON `{"runtimeClassName",
  "nodeSelector", "tolerations"}`) on the operator, rendered only when
  `runtimeClassName` is set; `nodeSelector` or `tolerations` without it fail
  the render. Each runner Job's pod runs under that RuntimeClass on those
  nodes, in place of `runner.placement`'s, which keeps sizing the agent's
  container and placing Agent Substrate's WorkerPool. The chart renders
  nothing else for it.
- The runner's image split, phase 2 (infrared-docs-internal
  `docs/runner-sandbox-and-image-split.md`; infrared-operator #209): env
  `INFRARED_AGENT_IMAGE` (`agent.image`, the agent's side of every agent step:
  a runner Job's agent container, the e2e container's copy of the runner's app
  and the source of an actor's agent image) on the operator, shaped and
  rendered as the components' images are, `infrared-runner-agent` under
  `image.registry`, only when its tag or digest is set; the platform release
  pins both as `infrared-core.agent.image.tag` and `.digest`. Empty, as by
  default, every container runs `runner.image`. Outside an umbrella a set pin
  is handed in `INFRARED_IMAGES` as `agent`, and an unset one never is: unset
  is `runner.image`, not the appVersion. The chart renders nothing else for it.
- infrared-docs-internal ADR 0127, decision 7, a role's own image (infrared-operator
  #265): env `INFRARED_ROLE_IMAGES` (`runner.roleImages`, the runner images an
  AgentRole may name in `spec.image`, each a whole reference pinned by digest,
  comma-joined) on the operator, and `templates/operator/agentrole-images-policy.yaml`,
  the ValidatingAdmissionPolicy `<fullname>-agentrole-images` and its binding, which
  deny an AgentRole written with any other image and let a write that leaves a
  role's image as it was pass; all rendered only when the list is set. The gitops
  template's AppProject `infrared` allows neither kind yet, so an install lists an
  image only once its project allows both. The chart renders nothing else for it:
  `spec.image`, the gate `spend` and `Organization.spec.billing.plan` come with the
  CRDs from `make sync-operator`, and no ClusterRole rule changed.
- infrared-docs-internal ADR 0106, the Anthropic API by each org's federation, keyless:
  env `INFRARED_ANTHROPIC_FEDERATION` and `INFRARED_ANTHROPIC_ORGANIZATION_ID`
  (`runner.anthropicFederation.enabled` and `.organizationID`) on the operator,
  rendered only when enabled; enabled without the organization fails the render.
  The operator makes each federated org's ServiceAccount `infrared-model` and
  mounts its token in the runner itself, and requests one for its videos under
  its generated rules. Enabled, the API gets `INFRARED_ANTHROPIC_ORGANIZATION_ID`
  too (F8 as amended: a federated org's story, merge and logo suggestions without
  a key), and its ClusterRole `create` on `serviceaccounts/token` with
  `resourceNames: [infrared-model]` and on `serviceaccounts`, rendered only then.
- infrared-docs-internal ADR 0107, a monthly agent budget for every org: env
  `INFRARED_DEFAULT_MONTHLY_BUDGET_USD` (`api.defaultMonthlyBudgetUSD`, `"100.00"`,
  the budget the API gives an org it makes) on the API alone, rendered whenever
  set, so by default; emptied, none is rendered and the API's own 100.00 holds.
  The schema takes what the API takes (dollars, at most two decimals, at most 16
  characters), since the API refuses to start on anything else. No rollout flag
  (the owner, 2026-12-11). `Organization.spec.monthlyBudget` comes with the CRDs
  from `make sync-operator`; the operator enforces it and no ClusterRole rule
  changed.
- The incident response's Fix plan, C19's second half, each agent step's
  own keys for its agent and e2e hosts: env `INFRARED_STEP_SECRET_REQUIRED`
  (`runner.stepSecret.required`) on the operator, rendered only when true.
  The operator writes each runner Job's Secret `<run>-<step>-hosts` in the
  org's namespace itself and gives each key to the runner and its one host;
  no template renders it, and the operator's Secret rules already cover it.
- The incident response's Fix plan, C34, each agent step's own MCP
  credential: env `INFRARED_STEP_MCP_CREDENTIALS`
  (`runner.stepMCPCredentials.enabled`) on the operator, rendered only when
  true. The operator writes the Secret `infrared-step-tokens` in the release
  namespace itself (each step token's hex SHA-256 and its record, kind `step`,
  in the shape of `infrared-api-tokens`), and infrared-api reads it from the
  Fix plan's C3 and C7 on; no template renders it, and the operator's and the
  API's Secret rules already cover it.
- The incident response's Fix plan, C15's second half (F28), a role lists
  the MCP tools it uses: env `INFRARED_MCP_TOOLS_LISTED_REQUIRED`
  (`runner.mcpToolsListed.required`) on the operator, rendered only when
  true. The operator puts `mcpToolsListedRequired` in every step's
  `spec.json`, and the runner leaves out a server the role lists none of the
  tools of; the chart renders nothing else for it.
- The install's own MCP servers for agent steps (workspace TODO 1447): env
  `INFRARED_RUNNER_MCP_SERVERS` (`runner.mcpServers`, as JSON) on the operator,
  rendered only when one is named. Each names a Secret of the release namespace
  that holds its token (made by a person or an ExternalSecret, never by a
  template), which the operator reads as each step starts; the operator's
  Secret rules already cover it.
- The incident response's Fix plan, C20, each org's own Gitea user for its
  agent steps: env `INFRARED_GITEA_STEPS_USER` and `INFRARED_GITEA_ADMIN_SECRET`
  (`infrared-gitea-admin`, the API's same Secret) on the operator, rendered
  only when `runner.giteaStepsUser.enabled` and `gitea.enabled`. The operator
  writes each org's Secret `gitea-steps` and the Gitea user and team itself;
  no template renders them.
- infrared-docs-internal ADR 0087, the stores' layout and the media store:
  env `INFRARED_STORES_ORG_LAYOUT` (`stores.orgLayout.enabled`) and
  `INFRARED_STORES_POLICIES` (`stores.policies.enabled`, which needs the
  layout: the render fails without it) on the operator, each rendered only
  when set and with `stores.enabled`; `INFRARED_MEDIA_STORE`
  (`summaryvideo.store`, rendered only when not `volume`, which needs
  `stores.enabled` and `summaryvideo.enabled`) on the operator and the API,
  and on the API `INFRARED_MEDIA_S3_ENDPOINT`, `INFRARED_MEDIA_S3_BUCKET` and
  the keys of the Secret `infrared-media-s3` with it, and the keys of
  `infrared-storage-reader-s3` whenever `stores.enabled`, wherever the media
  are (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, each `optional`), which
  the gitops template copies into the release namespace; no template renders
  them. Under `objectStore` the media volume stays mounted, read-only, and its
  claim kept, until `summaryvideo.storage.mount` is false (workspace TODO 678):
  then no volume, no `INFRARED_MEDIA_DIR` and no node affinity, the claim still
  rendered, and the render fails under any other store.
- The stores' objects outside the cluster (`stores.objectStore`, provider `gcs`;
  `s3` is reserved and refused): `INFRARED_OBJECT_STORE_PROVIDER` on the operator,
  the API and the restore's Job, `INFRARED_OBJECT_STORE_BUCKET_REGISTRY` and
  `INFRARED_OBJECT_STORE_BUCKET_MEDIA` on the operator, `INFRARED_MEDIA_BUCKET`
  and `INFRARED_REGISTRY_BUCKET` on the API, rendered only with a provider, and
  then no `INFRARED_MEDIA_S3_*`, no `INFRARED_STORAGE_READER_S3_*`, no media
  volume or claim, `INFRARED_MEDIA_STORE` `objectStore`, and a restore with no
  Postgres sidecar. No key is a value or a Secret here: the ServiceAccounts'
  grants are the bucket owner's.
- infrared-docs-internal `docs/home-defense.md` step 5, the metrics' door:
  env `INFRARED_METRICS_AUTH` (`observability.metricsAuth.stage`) and
  `INFRARED_METRICS_TOKEN_AUDIENCE` (`.audience`) on the operator, rendered
  only when the stage is not `off`, and `INFRARED_NODE_EXPORTER_AUTH`
  (`observability.nodeExporterAuth.enabled`) only when on. From `clients` on,
  the API and the operator take `INFRARED_METRICS_URL` from
  `observability.metricsAuth.url` and `INFRARED_METRICS_TOKEN_FILE`
  (`/var/run/secrets/infrared.darkshift.io/metrics/token`), a projected
  ServiceAccount token of the audience (volume `metrics-token`, 3600 s). The
  chart renders nothing else for them: the gitops template makes the door,
  its users and its NetworkPolicies, and the operator mounts the same token
  into the upgrade guard's Job.
- Workspace TODO 821, the API's memory: env `MEMORY_LIMIT` on the API, always
  rendered, its container's `limits.memory` in bytes from the downward API,
  with `divisor: "1"` spelled out: given none, the API server stores "0",
  which Argo CD, applying server-side, reads as drift. The API sets Go's soft
  limit to 90 percent of it; `GOMEMLIMIT` in `api.extraEnv` wins.
- Workspace TODO 1332, the operator's memory: the same env `MEMORY_LIMIT` on
  the operator, of its container `operator`; the manager sets Go's soft limit
  to 90 percent of it, and `GOMEMLIMIT` in `operator.extraEnv` wins. An
  operator older than it ignores it.
- Workspace TODO 823, the restore's memory: env `GOMEMLIMIT` on the Job
  `infrared-restore`'s container `restore`, `920MiB`, 90 percent of its 1Gi
  limit, set in the template because only the manager reads
  `MEMORY_LIMIT`, not the image's restore: a change to the limit changes it too.
- Catalog v0.55.0, a plan's follow-ups: env `INFRARED_FOLLOW_UPS`
  (`operator.followUps`) on the operator, rendered only when set. The chart
  renders nothing else for it: the operator files the issues and starts them,
  and `status.steps[].followUps` comes with the CRDs from `make sync-operator`.
  It does nothing until the pinned runner image reports follow-ups. With it
  on, a request asked in the simple view whose plan leaves follow-ups waits at
  triage, and the planning step carries `status.steps[].followUpsFiled`
  (`api/v0.154.0`).
- Catalog v0.56.0, reading the org's other Products: env
  `INFRARED_READ_ORG_REPOS` (`operator.readOrgRepos`) on the operator, rendered
  only when set. The chart renders nothing else for it: the operator mints each
  step's read-only credentials and puts them in the step's own Secret, and no
  ClusterRole rule changed. It does nothing until the pinned runner image reads
  `INFRARED_READ_TOKENS`.
- Workspace TODO 798, Fixes 1 and 6 (infrared-operator `api/v0.159.0`): env
  `INFRARED_SUPERSEDE_WAITING_RUNS` (`operator.supersedeWaitingRuns`) and
  `INFRARED_AGENT_ISSUES_SKIP_TRIAGE` (`operator.agentIssuesSkipTriage`) on the
  operator, each rendered only when true. The chart renders nothing else for
  them: the operator cancels the superseded run and passes the triage step
  itself, and no ClusterRole rule changed.
- infrared-docs-internal ADR 0115, the approvals role's agent gate
  (infrared-operator `api/v0.183.0`, workspace TODO 1027): env
  `INFRARED_AGENT_GATE` (`operator.agentGate`) on the operator, rendered only
  when true. The operator stops at start on any value but `true` or empty, so
  it is never rendered off. The chart renders nothing else for it: the operator
  decides each human step that names an agent itself, and no ClusterRole rule
  changed. `spec.optIn`, `spec.optInWorkflows`, mode `approve`,
  `spec.steps[].agent`, `status.steps[].commit` and `status.pushRounds` come
  with the CRDs from `make sync-operator`. No rollout flag: it stays off until
  the owner turns it on, install by install.
- The pass without review, pr-dangerous-approver (infrared-operator #296,
  workspace TODO 1200): env `INFRARED_APPROVE_WITHOUT_REVIEW`
  (`operator.approveWithoutReview`) on the operator, rendered only when true.
  The operator stops at start on any value but `true` or empty, so it is never
  rendered off. The chart renders nothing else for it: the operator passes a
  Product's work gate itself, with no model call and no Job, and no ClusterRole
  rule changed. `Product.spec.approveWithoutReview` (`agents` or `all`) and its
  rule that the platform Product refuses it come with the CRDs from
  `make sync-operator`. No rollout flag: a permanent switch, off by default
  everywhere, and saas1 keeps it off until an org-level control exists.
- infrared-docs-internal ADR 0100, install conformance and the private edge:
  env `INFRARED_CONFORMANCE_INSTALLS` (`conformance.installs.enabled`),
  `INFRARED_CONFORMANCE_DRILL_IMAGE` (`cli.image`, the platform's own `ir`
  image, shaped and rendered as the components' are, `infrared-cli` under
  `image.registry`, whose tag and digest the platform release pins as
  `infrared-core.cli.image.tag` and `.digest`; nothing else renders it) and
  `INFRARED_CONFORMANCE_DRILL_TOOLS_IMAGE`
  (`conformance.drill.toolsImage`, `registryToken.image`'s alpine/k8s, held
  equal) on the operator, all three only when enabled, and the render fails
  enabled without `cli.image`'s tag or digest, or without the tools image;
  `INFRARED_PRIVATE_EDGE`
  (`installation.privateEdge`) on the operator, rendered only when true, which
  needs `installation.edge: gateway` and fails beside `installation.tunnel`,
  `installation.previews.customHostnames` or a Cloudflare credential in
  `platformTokens`, each refusal saying why in one line;
  `INFRARED_EDGE_WORKLOAD_CLUSTERS` (`edge.workloadClusters`, ADR 0104 D2) and
  `INFRARED_EDGE_CHECKED_VISITS` (`edge.checkedVisits`) on
  the operator, rendered only when true. The operator stops at
  start on any value but `true` or empty (`false` too for the switch), so
  neither is rendered off. The chart renders nothing else for them: the
  operator makes each install run's drill Job, ConfigMap and Secrets in the
  release namespace, and its ClusterRole's rules already cover them.
- infrared-docs-internal ADR 0112, edge nodes: env `INFRARED_EDGE_NODES`
  (`edgeNodes.enabled`), `INFRARED_EDGE_NODES_NAMESPACE`,
  `INFRARED_EDGE_NODES_PROJECT`, `INFRARED_EDGE_NODES_SUBNETWORK` and
  `INFRARED_EDGE_NODES_SERVICE_ACCOUNT` on the operator, only when enabled, and
  `INFRARED_EDGE_NODES_IMAGE`, `INFRARED_EDGE_NODES_TAILNET_LOGIN_SERVER` (a
  trailing slash trimmed), `INFRARED_EDGE_NODES_ZONES` (`edgeNodes.zones`,
  comma-joined; workspace TODO 1074) and `INFRARED_EDGE_NODES_TAILNET_KEY_COMMAND`
  (`edgeNodes.tailnetKeyCommand`, which needs the login server: the render
  fails without it; the operator offers it and never runs it) only when set too; enabled without the
  project, the subnetwork or the service account fails the render. The
  operator writes what the install offers, the zones among it, on the
  Installation's status itself.
  `INFRARED_EDGE_NODES_REGISTRY` (`edgeNodes.registry`, workspace TODO 1044;
  infrared-operator #164), each node's read-only registry login, only when set
  too, which needs
  `registry.address` and `tenancy.registryPulls.enabled`: the render fails
  without them. The operator writes each node's login, the Secret
  `ir-org-<org>/edge-node-<name>-registry`, itself, and gives the node
  `registry.address` to mirror (`edge-registry-mirror`). With it the operator
  also makes the registry user `edge_publisher` (infrared-operator #184), which
  writes under `edge/**` alone, and writes its login, the Secret
  `registry-edge-publisher` in the release namespace, once the registry takes
  a push from it. No template renders either Secret, and no rule changed.
  `templates/operator/edge-nodes-rbac.yaml`, rendered only when enabled: a
  ClusterRole on `edgenodes`, their status and finalizers, and a Role in
  `edgeNodes.namespace` on `computeinstances.compute.cnrm.cloud.google.com`
  (with `delete`, which the operator's bootstrap rule never grants) and `get` and
  `delete` on Secrets (a node's used tailnet key, deleted once the node has
  reported; workspace TODO 1074), each bound to the operator's ServiceAccount. These rights are no
  generated rule: the reconciler carries no kubebuilder marker for them. The
  chart never makes that namespace, which Config Connector's setup owns, nor a
  node's tailnet Secret. The CRD comes with `make sync-operator`. The rollout
  flag `edgeNodes` is infrared-api's, set in `api.flags` and never here.
- infrared-docs-internal ADR 0129, cluster targets (workspace TODO 1388): env
  `INFRARED_EDGE_NODES_GKE` (`edgeNodes.gke`), `INFRARED_EDGE_NODES_GKE_TEMPLATE_VERSION`
  and `INFRARED_EDGE_NODES_GKE_BUNDLE` on the operator, only when edge nodes
  and `gke` are on, and `INFRARED_EDGE_NODES_GKE_VARIABLES` (`edgeNodes.gkeVariables`,
  `toJson`) only when set too. `gke` without `enabled`, `registry`,
  `tailnetLoginServer`, the tag or the bundle fails the render; the schema
  holds the tag to `vX.Y.Z`, the bundle to a digest and the inputs to strings
  under OpenTofu names. No right is added: the operator writes each cluster
  target's Cluster and builds it through the org's cloud account under the
  generated rules, and reads and retires the node's tailnet key under
  `edge-nodes-rbac.yaml`'s Role, as for a VM.
- infrared-docs-internal ADR 0133, blocking an attacking address (workspace TODO
  1410): env `INFRARED_ADDRESS_BLOCKS` (`addressBlocks.enabled`),
  `INFRARED_ADDRESS_BLOCKS_CLOUDFLARE_ACCOUNT` (`addressBlocks.cloudflare.accountID`)
  and, only when set too, `INFRARED_ADDRESS_BLOCKS_NEVER_BLOCK`
  (`addressBlocks.neverBlock`, `toJson`, a list of `{"cidr", "name"}`) on the
  operator and the API, only when enabled, and on the operator alone
  `INFRARED_ADDRESS_BLOCKS_TOKEN_SECRET` and `INFRARED_ADDRESS_BLOCKS_TOKEN_KEY`
  (`addressBlocks.cloudflare.tokenSecret`, `.tokenKey`): the API is never told
  where the Cloudflare token is. Enabled without the account fails the render. The
  operator stops at start on a setting it cannot use, so the schema refuses the
  same shapes first. `templates/operator/address-blocks-rbac.yaml`, rendered only
  when enabled: a ClusterRole on `addressblocks` (with `delete`, which the
  operator's bootstrap rule never grants), their status and finalizers, bound to
  the operator's ServiceAccount; no generated rule, since the reconciler carries no
  kubebuilder marker. The operator's rules at Cloudflare name the install by
  `INFRARED_CLUSTER_NAME`. No template writes the token's key, nor the Secret
  `infrared-security-alert-webhook` (key `token`), the alert webhook's own token,
  which the API reads under the rule on Secrets it already had. The CRD comes with
  `make sync-operator`. The rollout flag `addressBlocks` is infrared-api's, set in
  `api.flags` and never here.
- Managed workstations (workspace TODO 1571): env `INFRARED_MANAGED_WORKSTATIONS`
  (`managedWorkstations.enabled`) on the operator alone, only when enabled.
  `templates/operator/managed-workstations-rbac.yaml`, rendered only then: a
  ClusterRole that reads `workstations` and `workstationplaces`, patches the first
  and the status of both, and deletes neither, bound to the operator's
  ServiceAccount; no generated rule, since neither reconciler carries a kubebuilder
  marker. Each workstation's keys, the Secret `workstation-key-<its home's ID>` in
  the release namespace, are written under the generated rules on Secrets. What the
  operator may do on a place's cluster is that cluster's to grant: no template
  renders anything for it. The CRDs come with `make sync-operator`.
- infrared-docs-internal ADR 0122, Valkey, the API's shared cache, one value
  for both sides, `cache.valkey.enabled`, rendered only when true. On the
  operator, env `INFRARED_CACHE_VALKEY`; the operator stops at start on any
  value but `true` or empty, so it is never rendered off. On the API alone
  (workspace TODO 1089), env `INFRARED_CACHE_ADDRESS` (`cache.valkey.address`,
  `valkey.infrared-cache.svc:6379`), `INFRARED_CACHE_USERNAME`
  (`cache.valkey.username`, rendered only when set) and
  `INFRARED_CACHE_PASSWORD_FILE` (`/var/run/infrared/cache/password`, from the
  Secret `cache.valkey.passwordSecret.name`, `infrared-valkey`, key `.key`,
  `password`, mounted optional and never through a subPath, rendered only when
  the name is set). The chart renders nothing else for it: the gitops template
  runs Valkey in the namespace `infrared-cache`, its fence, and copies its
  password into the release namespace as that Secret, which no template here
  renders, and no ClusterRole rule changed. The template's `infrared`
  Application does not carry the value, so an install's values file turns it
  on and off. Off, each API replica keeps its cache in its own memory.
- Workspace TODO 1117, Slack for the install's own alerts: env
  `INFRARED_ALERTS_SLACK` (`observability.alerts.slack.enabled`) on the
  operator, rendered only when true; the operator stops at start on any value
  but `true` or empty, so it is never rendered off. `platformTokens.alertsSlackWebhook`
  writes the key `alerts-slack-webhook` of `infrared-platform-tokens`, only
  `https://hooks.slack.com/services/...`, refused without printing it. The
  chart renders nothing else for it: the gitops template copies the key into
  `monitoring` and points Alertmanager at it, and no ClusterRole rule changed.
  The template's `infrared` Application does not carry the value, so an
  install's values file turns it on and off.
- Workspace TODO 1489, private Go modules for Products on Gitea: env
  `INFRARED_GITEA_GO_MODULES` (`operator.giteaGoModules`) on the operator,
  rendered only when true; the operator stops at start on any value but `true`
  or empty, so it is never rendered off. The chart renders nothing else for it:
  the operator writes each Gitea org's `gitea-git-credentials-<org>` Secret in
  the org's builds namespace and binds `GOPRIVATE` and the Secret onto
  qualifying `go` and `auto` kpack `Image`s, under the Secret rules its
  ClusterRole already had.
- Workspace TODO 244, Infrared's approval at the forge on Gitea: env
  `INFRARED_GITEA_REVIEW_USER` (`operator.giteaReviewUser.enabled`) on the
  operator, rendered only when true and `gitea.enabled`, with
  `INFRARED_GITEA_ADMIN_SECRET`, which is rendered once whether or not
  `runner.giteaStepsUser.enabled` is on too. The chart renders nothing else for
  it: the operator writes each org's `gitea-review` Secret in the org's
  namespace, under the Secret rules its ClusterRole already had.
- Every new value goes in `values.yaml`, `values.schema.json` and the README
  table. Every behaviour worth keeping gets an assertion in `scripts/verify.sh`.
- Flags (infrared-docs-internal ADR 0058 and 0061) are declared in infrared-api,
  never here: `api.flags` takes any camelCase key, and the API lists a key no
  release declares as unknown and ignores it, so neither a new rollout flag nor
  its retirement changes the chart. What an install opts into elsewhere is a
  value here, off by default: for the operator, runner or code index, rendered
  on the operator only when set, as `stores.singleNode` is
  `INFRARED_STORES_SINGLE_NODE` (until the operator reads flags, ADR 0061
  decision 9); for a new object the chart renders, `<thing>.enabled: false`;
  never `api.flags`. Such a value retires the other way round from a flag: the
  schema refuses an unknown key, so every values file drops it first and the
  schema follows in a later release.
- `make verify` must pass before a PR. Pin every upstream version.
- Never apply from CI; CI only verifies and publishes the chart. AWS work uses
  the `darkshift-preprod` profile only, never the default profile.
- Commits: conventional commits. No AI attribution lines in commits or PRs.
