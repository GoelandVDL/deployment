// Checks run on every pull request: `dagger check --module ci`.
package ci

import (
	"context"
	"strings"

	"dagger.io/dagger/core"
)

const (
	yamllintVersion   = "1.38.0"
	kustomizeImage    = "registry.k8s.io/kustomize/kustomize:v5.8.3"
	kubeconformImage  = "ghcr.io/yannh/kubeconform:v0.8.0-alpine"
	gitleaksImage     = "ghcr.io/gitleaks/gitleaks:v8.30.1"
	yamllintBaseImage = "python:3.13-alpine"

	// Kubernetes version the manifests are validated against: keep in step with the clusters.
	kubernetesVersion = "1.34.0"

	// kubeconform ships the core Kubernetes schemas. The Argo CD and Sealed Secrets CRDs come
	// from this community catalog.
	crdSchemas = "https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/" +
		"{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
)

// Every directory with a kustomization.yaml is something Argo CD or kustomize can build.
const buildAll = `
set -eu
status=0
for file in $(find . -name kustomization.yaml | sort); do
  dir=$(dirname "$file")
  echo "== $dir"
  if ! out=$(kustomize build "$dir" 2>&1); then
    echo "$out"
    status=1
    continue
  fi
  @VALIDATE@
done
@EXTRA@
exit $status
`

var kubeconform = "/kubeconform -strict -summary -kubernetes-version " + kubernetesVersion +
	" -schema-location default -schema-location '" + crdSchemas + "'"

// Validate what kustomize printed.
var validateBuild = `printf "%s\n" "$out" | ` + kubeconform + ` || status=1`

// Plain manifests that Argo CD syncs from a directory (the sealed secrets), not through kustomize.
var validateSecrets = `
for dir in $(find clusters -type d -name secrets | sort); do
  echo "== $dir"
  ` + kubeconform + ` "$dir" || status=1
done
`

type Ci struct {
	// +private
	Source *core.Directory
}

func New(ws *core.Workspace) *Ci {
	return &Ci{
		Source: ws.Directory("/", core.WorkspaceDirectoryOpts{
			Exclude:   []string{"**/.git", "**/.dagger"},
			Gitignore: true,
		}),
	}
}

func (m *Ci) inSource(image string) *core.Container {
	return core.NewContainer().
		From(image).
		WithDirectory("/src", m.Source).
		WithWorkdir("/src")
}

// kubeconform's image, with the kustomize binary added.
func (m *Ci) kustomize() *core.Container {
	binary := core.NewContainer().From(kustomizeImage).File("/app/kustomize")
	return m.inSource(kubeconformImage).
		WithFile("/usr/local/bin/kustomize", binary, core.ContainerWithFileOpts{Permissions: 0o755})
}

func buildScript(validate, extra string) string {
	return strings.NewReplacer("@VALIDATE@", validate, "@EXTRA@", extra).Replace(buildAll)
}

// Lint every YAML file with yamllint (rules in .yamllint).
// +check
func (m *Ci) Yamllint(ctx context.Context) error {
	_, err := m.inSource(yamllintBaseImage).
		WithExec([]string{"pip", "install", "--quiet", "--no-cache-dir", "yamllint==" + yamllintVersion}).
		WithExec([]string{"yamllint", "--strict", "."}).
		Sync(ctx)
	return err
}

// Build every kustomization (each cluster, its Mimir overlay and each app).
// +check
func (m *Ci) KustomizeBuild(ctx context.Context) error {
	_, err := m.kustomize().
		WithExec([]string{"sh", "-c", buildScript(":", "")}).
		Sync(ctx)
	return err
}

// Build every kustomization and validate the result against the Kubernetes and CRD schemas.
// +check
func (m *Ci) Schema(ctx context.Context) error {
	_, err := m.kustomize().
		WithExec([]string{"sh", "-c", buildScript(validateBuild, validateSecrets)}).
		Sync(ctx)
	return err
}

// Scan the files for secrets with gitleaks (rules in .gitleaks.toml).
// +check
func (m *Ci) Gitleaks(ctx context.Context) error {
	_, err := m.inSource(gitleaksImage).
		WithExec([]string{"gitleaks", "dir", "/src", "--config", "/src/.gitleaks.toml", "--no-banner", "--redact", "--verbose"}).
		Sync(ctx)
	return err
}
