# deployment

GitOps for the `local`, `dev` and `prod` clusters: Argo CD using the app-of-apps pattern.
Each cluster runs its own Argo CD, which syncs `clusters/<cluster>` from `main`.
`local` is a k3s cluster. The `dev` and `prod` hostnames are still placeholders.

| App | What | Namespace |
| --- | --- | --- |
| `argocd` | Argo CD, manages itself | `argocd` |
| `sealed-secrets` | Sealed Secrets controller, for `kubeseal`-encrypted secrets in git | `sealed-secrets` |
| `grafana` | Grafana, with Mimir/Loki/Tempo datasources | `monitoring` |
| `mimir` | Metrics (monolithic, plain manifests: no single-pod chart exists) | `monitoring` |
| `loki` | Logs (single binary) | `monitoring` |
| `tempo` | Traces (single binary), span metrics + service graph into Mimir | `monitoring` |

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
    targetRevision: main
    path: clusters/<cluster>/secrets/argocd
```

## Secrets

Each cluster has its own controller key: seal against the target cluster, keep the result in
`clusters/<cluster>/secrets/<app>/`, and back up each key separately.

Seal with `kubeseal` (CLI: `mise use -g kubeseal`; controller `sealed-secrets-controller` in `sealed-secrets`, key renewal disabled;
`export SEALED_SECRETS_CONTROLLER_NAMESPACE=sealed-secrets` saves passing `--controller-namespace`):

```bash
CLUSTER=local scripts/seal-secret.sh APP NAMESPACE NAME key=value
```

It writes `clusters/<cluster>/secrets/APP/NAME.sealed.yaml`. Run it without arguments for the
other ways to pass values and for the kube context it picks for each cluster.

Back up the controller key (keep it outside git) so sealed secrets survive a cluster rebuild:

```bash
kubectl -n sealed-secrets get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml \
  > sealed-secrets-key-backup.yaml
```

On a rebuilt cluster, before step 3: `kubectl create namespace sealed-secrets && kubectl apply -f sealed-secrets-key-backup.yaml`.

## Observability: sending app telemetry

Push from your apps, OTLP preferred (in-cluster addresses):

| Signal | OTLP | Other |
| --- | --- | --- |
| Metrics | `http://mimir.monitoring.svc:9009/otlp` (HTTP) | Prometheus remote write `http://mimir.monitoring.svc:9009/api/v1/push` |
| Logs | `http://loki.monitoring.svc:3100/otlp` (HTTP) | Loki push `http://loki.monitoring.svc:3100/loki/api/v1/push` |
| Traces | `tempo.monitoring.svc:4317` (gRPC), `http://tempo.monitoring.svc:4318` (HTTP) | Jaeger, Zipkin `:9411` |

Nothing scrapes Prometheus `/metrics` endpoints: apps push. To scrape, add a collector
(Grafana Alloy or the OpenTelemetry Collector) as another app that remote-writes to Mimir.

## UI

These are the `local` addresses; other clusters set theirs in `clusters/<cluster>/patches/`.

<http://argocd.localhost> (Traefik ingress on the k3s node; `*.localhost` resolves to
loopback), user `admin`. On a fresh install the initial password is in
`kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`;
change it in the UI, then delete that secret.

<http://grafana.localhost>, user `admin`, password in
`kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d`.
It comes from `clusters/local/secrets/grafana/`. Grafana only reads it when it creates its database,
so after changing it run:

```bash
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d \
  | kubectl -n monitoring exec -i deploy/grafana -c grafana -- grafana cli admin reset-admin-password --password-from-stdin
```

`dev` and `prod` have no sealed password yet, so the chart generates one into the `grafana` secret.

## Layout

```
apps/<name>/        shared by all clusters: application.yaml, values.yaml or manifests/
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
- **Leaving an app out:** remove it from `resources` (and its patch from `patches`).

A change under `apps/` reaches every cluster on the next sync.
