# deployment

GitOps for the `local`, `dev` and `prod` clusters: Argo CD using the app-of-apps pattern.
Each cluster runs its own Argo CD, which syncs `clusters/<cluster>`: `local` and `dev` from the `dev` branch,
`prod` from `main` (protected, changes arrive by approved pull request).
`local` is a k3s cluster. The `dev` and `prod` hostnames are still placeholders.

| App              | What                                                               | Namespace        |
| ---------------- | ------------------------------------------------------------------ | ---------------- |
| `argocd`         | Argo CD, manages itself                                            | `argocd`         |
| `sealed-secrets` | Sealed Secrets controller, for `kubeseal`-encrypted secrets in git | `sealed-secrets` |
| `grafana`        | Grafana, with Mimir/Loki/Tempo datasources                         | `monitoring`     |
| `mimir`          | Metrics (monolithic, plain manifests: no single-pod chart exists)  | `monitoring`     |
| `loki`           | Logs (single binary)                                               | `monitoring`     |
| `tempo`          | Traces (single binary), span metrics + service graph into Mimir    | `monitoring`     |
| `otel-collector` | Single OTLP endpoint for apps, forwards to Mimir, Loki and Tempo   | `monitoring`     |
| `cnpg`           | CloudNativePG operator, runs the PostgreSQL clusters of the apps   | `cnpg-system`    |
| `goeland-poc`    | Goéland POC (`local` only): server + PostGIS, own chart            | `goeland-poc`    |

Each LGTM component is one pod on a `local-path` volume, and keeps data **90 days max**
(Mimir `compactor_blocks_retention_period`, Loki `retention_period`, Tempo `retention`).

## Bootstrap (new cluster)

```bash
CLUSTER=local   # local, dev or prod
export KUBECONFIG=<path to the cluster's kubeconfig>   # k3s default: /etc/rancher/k3s/k3s.yaml

# 1. Argo CD
helm upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
  --version 10.18.0 -n argocd --create-namespace -f apps/argocd/values.yaml --wait

# 2. Repo credential. This repo is private: put a GitHub fine-grained token
#    (repository GoelandVDL/deployment, Contents: read-only) in ./.token (gitignored).
kubectl -n argocd create secret generic repo-deployment \
  --from-literal=type=git \
  --from-literal=url=https://github.com/GoelandVDL/deployment.git \
  --from-literal=username=git \
  --from-file=password=<(tr -d '\r\n' < .token)
kubectl -n argocd label secret repo-deployment argocd.argoproj.io/secret-type=repository
kubectl -n argocd annotate secret repo-deployment sealedsecrets.bitnami.com/managed=true

# 3. App of apps
kubectl apply -f bootstrap/$CLUSTER.yaml
```

After step 3 Argo CD manages itself (`apps/argocd/application.yaml`, same chart and
`apps/argocd/values.yaml`) and picks up the cluster's overrides, including its hostname. From then on, change Argo CD by editing that
values file or the chart version in `apps/argocd/application.yaml` and pushing. Don't
`helm upgrade` it by hand anymore.

### Putting the repo credential in git (optional)

Once the `sealed-secrets` app is healthy, seal the credential so a rebuilt cluster
gets it from git (restoring the controller key first, see below):

```bash
kubectl -n argocd create secret generic repo-deployment \
  --from-literal=type=git \
  --from-literal=url=https://github.com/GoelandVDL/deployment.git \
  --from-literal=username=git \
  --from-file=password=<(tr -d '\r\n' < .token) --dry-run=client -o yaml \
  | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
  | kubeseal --controller-namespace sealed-secrets -o yaml > clusters/$CLUSTER/secrets/argocd/repo-deployment.sealed.yaml
```

(`mkdir -p clusters/$CLUSTER/secrets/argocd` first.) Then add this patch to
`clusters/<cluster>/patches/argocd.yaml` and push:

```yaml
- op: add
  path: /spec/sources/-
  value:
    repoURL: https://github.com/GoelandVDL/deployment.git
    targetRevision: <branch>   # the cluster's branch
    path: clusters/<cluster>/secrets/argocd
```

## Goéland POC

The server of [go-cloud-k8s-poc-2026](https://github.com/lao-tseu-is-alive/go-cloud-k8s-poc-2026)
and its database, `local` only for now (`dev` and `prod` don't list the app).
The `goeland-poc` app syncs a chart that is in this repository, `apps/goeland-poc/chart`:

| Resource | What |
| --- | --- |
| `Cluster` `goeland-db` | PostGIS 17 by CloudNativePG (`cnpg` app), one instance on a `local-path` volume. Created with the database `goeland` owned by `goeland`, and PostGIS, pgcrypto, pg_trgm and unaccent installed (PostGIS needs a superuser, so the operator does it, not the migration). Managed role `goeland_app` |
| `Deployment` `goeland-poc` | One replica, `Recreate` (documents are on a node-local volume: never two writers). Init container `goeland-server migrate` runs as the owner `goeland` and grants `goeland_app`; the server runs as `goeland_app` with `GOELAND_DB_MIGRATE=verify` (the two roles of the app's `docs/PRODUCTION_READINESS.md` §2). Probes `/health` and `/readiness` |
| `PersistentVolumeClaim` `goeland-poc-documents` | Uploaded documents and case exports, 5Gi |
| `ConfigMap`, `Service`, `Ingress` | The server's settings, `goeland-poc.localhost` (Traefik) |

The server reaches the database with `sslmode=verify-full`, checked against the cluster CA that
CloudNativePG publishes in the `goeland-db-ca` secret (the app refuses a remote database otherwise).
Traces go to the OTLP collector.

**Secrets** (namespace `goeland-poc`, sealed in `clusters/local/secrets/goeland-poc/`):

| Secret | Content | Read by |
| --- | --- | --- |
| `goeland-poc-secrets` | `GOELAND_DEV_TOKEN`, the bearer token of auth mode `dev` | server and migration |
| `goeland-poc-db-runtime` | type `kubernetes.io/basic-auth`: `goeland_app` and its password | the server, and the operator to create the role |
| `goeland-db-app` | the owner `goeland` and its password, generated by CloudNativePG, not in git | the migration |
| `goeland-db-ca` | the database CA, generated by CloudNativePG, not in git | server and migration |

To rotate or recreate the first two (the values never touch the terminal):

```bash
openssl rand -hex 24 | tr -d '\n' > /tmp/dev-token   # then delete the file
CLUSTER=local scripts/seal-secret.sh goeland-poc goeland-poc goeland-poc-secrets GOELAND_DEV_TOKEN=@/tmp/dev-token
CLUSTER=local SECRET_TYPE=kubernetes.io/basic-auth scripts/seal-secret.sh goeland-poc goeland-poc goeland-poc-db-runtime \
  username=goeland_app password=@/tmp/db-password
```

After changing the token, restart the server (`kubectl -n goeland-poc rollout restart deploy/goeland-poc`).

**Auth mode is `dev`**: one administrator user, signing in on the SPA with the token, which suits
a local cluster only. The `jwt` mode needs `go-cloud-k8s-auth` (`JWT_SECRET`, `JWT_ISSUER_ID` in
`goeland-poc-secrets`, `AUTH_SERVER_URL`); set it with `valuesObject` in `clusters/<cluster>/patches/goeland-poc.yaml`
(every `GOELAND_*` setting is `config.*` in the chart values).

**Upgrading** the server: change `image.tag` in `apps/goeland-poc/chart/values.yaml` (Renovate does it too);
the init container applies the new migrations. Migrations only go forward: take a backup first
(`kubectl cnpg backup` needs a configured backup target, there is none yet). Not done here:
mail (no SMTP relay, notifications stay in the app), a separate `goeland-server notify` worker, and
backups of the database and of the documents volume.

The operator is a separate app (`cnpg`, sync wave `-1`) so that the `Cluster` CRD exists before
`goeland-poc` syncs. Every `Cluster` of another app would use it too.

## Secrets

### Sealed Secret Controller

Each cluster has its own controller key, back up each key separately:

```bash
# for each cluster run
kubectl -n sealed-secrets get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml \
  > sealed-secrets-key-backup.yaml
```

On a rebuilt cluster, before step 3: `kubectl create namespace sealed-secrets && kubectl apply -f sealed-secrets-key-backup.yaml`.

### Creating new secrets

This helper script easily let's you create a secret against the target cluster:

```bash
CLUSTER=local scripts/seal-secret.sh APP NAMESPACE NAME key=value
```

It writes `clusters/<cluster>/secrets/APP/NAME.sealed.yaml`. Run it without arguments for the
other ways to pass values and for the kube context it picks for each cluster.

## Observability: sending app telemetry

Send OTLP from your apps to the collector, whatever the signal:

```
OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector.monitoring.svc:4318   # HTTP
OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector.monitoring.svc:4317   # gRPC
```

It adds Kubernetes attributes and forwards to Mimir, Loki and Tempo. Container stdout is not
collected.

Nothing scrapes Prometheus `/metrics` endpoints: apps push. To scrape, add a
`prometheus` receiver to `apps/otel-collector/values.yaml`.

## UI

These are the `local` addresses; other clusters set theirs in `clusters/<cluster>/patches/`.

<http://argocd.localhost> (Traefik ingress on the k3s node; `*.localhost` resolves to
loopback), user `admin`. On a fresh install the initial password is in
`kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`;
change it in the UI, then delete that secret.

<http://goeland-poc.localhost>: the Goéland SPA, sign in with the dev token, which
`scripts/get_k8s_dev_token.sh` copies to the clipboard (`-p` prints it).

<http://grafana.localhost>, user `admin`, password in
`kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d`.
It comes from `clusters/local/secrets/grafana/`. Grafana only reads it when it creates its database,
so after changing it run:

```bash
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d \
  | kubectl -n monitoring exec -i deploy/grafana -c grafana -- grafana cli admin reset-admin-password --password-from-stdin
```

`dev` and `prod` have no sealed password yet, so the chart generates one into the `grafana` secret.

## CI

Pull requests run these checks (Dagger module in `.dagger/modules/ci/`, workflow in
`.github/workflows/ci.yaml`):

| Check             | What                                                                                                                             |
| ----------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| `yamllint`        | YAML style and syntax, rules in `.yamllint`                                                                                      |
| `kustomize-build` | `kustomize build` of every cluster, its Mimir overlay and every app                                                              |
| `schema`          | The same output, plus `clusters/*/secrets`, validated with kubeconform against the Kubernetes and Argo CD / SealedSecret schemas |
| `gitleaks`        | Secret scan, config in `.gitleaks.toml`                                                                                          |

Run them locally (Docker and the [Dagger CLI](https://docs.dagger.io/) `v1.0.0-beta.31` needed):

```bash
dagger check                      # all
dagger check --check ci/schema    # one
```

`go-sdk/generate/stale` also runs: it fails if the generated code in `.dagger/modules/ci` is out of
date. Fix it with `dagger generate`.

Helm charts are not rendered here, so a wrong value passed to a chart is not caught. That includes
`apps/goeland-poc/chart`: check it with `helm lint` and `helm template` (see Layout).

## Dependency updates

[Renovate](https://docs.renovatebot.com/) (`renovate.json`) opens pull requests against `dev` on Mondays before 6am for:

- the Helm chart versions in `apps/*/application.yaml`
- the Mimir image in `apps/mimir/manifests/`
- the Goéland image and the PostGIS image in `apps/goeland-poc/chart/values.yaml`
- the CI tools in `.dagger/modules/ci/main.go` (one grouped pull request)
- the GitHub Action in `.github/workflows/ci.yaml`

Not covered: the Dagger CLI version (`DAGGER_VERSION` in the workflow, bump it with `dagger generate`
and commit `dagger.lock`) and the Dagger SDK. After a CI tool bump, run `dagger check` once and
commit the `dagger.lock` change to pin the new image digest.

## Layout

```
apps/<name>/        shared by all clusters: application.yaml, values.yaml, manifests/ or chart/
clusters/<cluster>/
  kustomization.yaml    apps this cluster runs, and its patches
  patches/<app>.yaml    overrides to an Application
  mimir/                overlay on apps/mimir/manifests
bootstrap/<cluster>.yaml  root Application, applied by hand once
```

Overrides are all Kustomize (preview with `kubectl kustomize clusters/<cluster>`):

- **Helm values:** add keys under `valuesObject` in `patches/<app>.yaml`. They are merged over
  `apps/<app>/values.yaml`. A new patch file also needs an entry in `kustomization.yaml`.
- **Chart version:** `op: replace`, `path: /spec/sources/0/targetRevision`.
- **Mimir:** add `patches` to `clusters/<cluster>/mimir/kustomization.yaml`.
- **Goéland chart:** values go under `valuesObject` in `patches/goeland-poc.yaml` too, over the defaults of
  `apps/goeland-poc/chart/values.yaml`. Render it with
  `helm template goeland-poc apps/goeland-poc/chart --set ingress.host=goeland-poc.localhost`.
- **Leaving an app out:** remove it from `resources` (and its patch from `patches`).

A change under `apps/` reaches every cluster on the next sync.
