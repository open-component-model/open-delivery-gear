# Deploying the Open Delivery Gear Locally

This guide will help you deploy a custom Open Delivery Gear (ODG) on your local
machine using [KinD](https://kind.sigs.k8s.io/). If you encounter any problems,
please feel free to [open an issue](https://github.com/open-component-model/open-delivery-gear/issues/new?template=bug.md)
so that we can improve this process or documentation.

## Prerequisites
To get started, you first of all need to install the required toolchain:
- [Kubectl](https://kubernetes.io/docs/tasks/tools)
- [KinD](https://kind.sigs.k8s.io/docs/user/quick-start/#installation)
- [Helm](https://helm.sh/docs/intro/install)
- [OCM CLI](https://github.com/open-component-model/open-component-model#ocm-cli)

## Configuration
To customise ODG according to your needs, you have to adjust the [values file](https://github.com/open-component-model/open-delivery-gear/blob/main/local-setup/kind/values.yaml).
There are already reasonable defaults available for most entries, however,
following entries must still be provided:
- OCI registry credentials to access desired component descriptors and
resources via `secrets.oci-registry` (in case they are not publicly available)
- GitHub credentials via `.secrets.github` or `.secrets.github-app` (both to
allow authentication within ODG itself as well to access necessary
repositories)
- GitHub App credentials to allow OAuth  
    (1) Go to your GitHub organisation's settings  
    (2) Developer settings -> GitHub Apps -> New GitHub App  
    (3) Fill in the form ("Callback URL" -> `http://localhost:3000`, "Request
    user authorisation (OAuth) during installation" -> `True`, other checkboxes
    -> `False`)  
    (4) Fill in `client_id`, `client_secret` and desired `role_bindings` via
    `secrets.oauth-cfg`  

## Start-Up
To create a local Kubernetes cluster and deploy ODG from local source, run
`make kind-from-local-folders`. This is the recommended approach for development
— it builds `odg-core` and `odg-ui` from sibling checkouts, spins up a fresh
cluster, and installs all Helm charts from local source (no OCM lookup). It
requires sibling checkouts of `odg-core` and `odg-ui` next to this repository.
See [Developing from local source](#developing-from-local-source-recommended) below.

To deploy a published ODG release instead, run `make kind-up`. If you want to
deploy a specific version, set the environment variable `ODG_VERSION`. Otherwise,
the OCM CLI is used to retrieve the greatest release version from
`ghcr.io/open-component-model` (release candidates and snapshots are skipped; set
`ODG_VERSION` to use one of them).
Upon execution, this command will create `<REPO_ROOT>/local-setup/kind/kubeconfig` which can be used
to interact with the ODG cluster. Also, it will forward the delivery-service to
`http://localhost:5000` and the delivery-dashboard to `http://localhost:3000`.
These port-forwards restart themselves when the pods restart (for example after
`make kind-local-image` or `make kind-observability-on`). They stop when the
cluster is gone. Logs are in `/tmp/pf-delivery-*.log`.

## Configuration Update
To update the ODG deployment in case your local configuration has changed, just
run the `make kind-update` command. This will upgrade the existing Helm charts
and re-apply your configuration settings without the need to re-create your
KinD cluster.

## Termination
If you wish to stop ODG and delete the KinD cluster, you have to run
`make kind-down`. When using `make kind-up`, the database storage is
permanently stored on the host machine and will _not_ be deleted by
`make kind-down`. To also clear the database storage in that case, delete the
`/var/delivery-db` directory. When using `make kind-from-local-folders`, the
database runs inside the cluster with no host-mount, so `make kind-down` removes
everything.

## External PostgreSQL

By default, `make kind-up` deploys a bundled PostgreSQL instance inside the
KinD cluster. If you want to use a managed or external PostgreSQL database
instead, add a `hostname` to the `delivery-db` secret in
`local-setup/kind/secrets-local.yaml`:

```yaml
secrets:
  delivery-db:
    local:
      username: postgres
      password: <password>
      hostname: <host>   # e.g. host.docker.internal
      port: 5432         # optional, defaults to 5432
      database: ""       # optional
```

When `hostname` is set, `make kind-up` and `make kind-update` will
automatically skip the bundled `delivery-db` Helm chart. The bootstrapping
chart picks up `hostname` from the secret values and uses it directly in the
connection URL.

## Extensions
ODG extensions can be dynamically added to your installation. Therefore, the
configuration of the extensions must be done via `extensions_cfg` in the
[values file](https://github.com/open-component-model/open-delivery-gear/blob/main/local-setup/kind/values.yaml).

## Developing from local source (recommended)

`make kind-from-local-folders` builds both images from sibling checkouts of
`odg-core` and `odg-ui`, spins up a fresh cluster, and installs all Helm
charts from local source — no OCM lookup or published release needed. The image
tag is read automatically from the wheel that was just built; override with
`TAG=<version>`.

Requirements: `odg-core` and `odg-ui` checked out as siblings of this repo
(`../odg-core`, `../odg-ui`). Override with env vars:

```bash
ODG_CORE=/path/to/odg-core ODG_UI=/path/to/odg-ui make kind-from-local-folders
```

Typical flow:

```bash
make kind-down                      # tear down any existing cluster
make kind-from-local-folders        # build, load, install — all in one step
```

The script:
1. Cleans `odg-core/dist/`, runs `make build-clients`, `make build-core`, `make build-docker-local`
2. Builds `delivery-dashboard` from `odg-ui/Dockerfile`
3. Creates a fresh kind cluster with a plain `postgres:17-alpine` database
4. Installs `bootstrapping`, `delivery-service`, `delivery-dashboard`, and `extensions` charts from local paths
5. Sets up port-forwards: `delivery-dashboard` → http://localhost:3000, `delivery-service` → http://localhost:5000

After making further code changes, run `make kind-from-local-folders` again (it
tears down and recreates) or use `make kind-local-image TAG=<tag>` to swap only
the image into an already-running cluster (see below).

## Developing with a local odg-core build (image swap only)

Use this when you want to reload a changed `odg-core` image into an **already
running** cluster without tearing it down. This works with both
`kind-from-local-folders` and `kind-up` clusters.

```bash
# in odg-core: build the image, e.g. ODG_CORE_LIBS_VERSION=0.1391.0 make build-docker-local
kind load docker-image odg-core:0.1391.0 --name odg-local
make kind-local-image TAG=0.1391.0
```

`make kind-local-image TAG=<tag>` sets the image of every ODG Deployment and
CronJob (delivery-service plus all extensions) to `odg-core:<tag>` and waits
for the rollouts. It refuses to run if the image is not loaded into the KinD
cluster yet — run `kind load docker-image odg-core:<tag>` first (the cluster
name defaults to `odg-local`). The script only changes the image; it does not
touch any other configuration.

## Observability

To add metrics, logs, traces and dashboards on top of your local ODG, run:

    make kind-observability-on

You need a checkout of the [odg-observability](https://github.com/open-component-model/odg-observability)
repository. By default the script looks for it next to this repository
(`../odg-observability`). To use a different location, set the environment
variable `ODG_OBSERVABILITY`:

    ODG_OBSERVABILITY=/path/to/odg-observability make kind-observability-on

Everything runs inside the KinD cluster — nothing is started on your Mac.

### Traces (OpenTelemetry)

`make kind-observability-on` also enables OTel tracing on all ODG workloads:
it patches the `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_SERVICE_NAME`,
`OTEL_SEMCONV_STABILITY_OPT_IN` and `OTEL_RESOURCE_ATTRIBUTES` environment variables onto every ODG Deployment
and CronJob so spans are exported to the in-cluster collector. The patch is
idempotent and does not change images or Helm releases — you can re-run
`make kind-observability-on` at any time, also after `make kind-local-image`,
without losing your local image (and vice versa).

Spans land in two places in the in-cluster OpenSearch (open http://localhost:5601):

- Discover → `traces-otel-v1`: raw spans, written by the collector.
- Observability → Trace Analytics: traces, services and service map. The collector
  also sends spans to a local Data Prepper, which writes `otel-v1-apm-span-*` and
  `otel-v1-apm-service-map`. This is the same view as BTP Cloud Logging in
  production, which runs its own Data Prepper. Traces show up about 10 s after
  the request.

> [!NOTE]
> Tracing only produces spans if the workload's image contains the OTEL SDK.
> If your ODG_CORE image build predates the SDK, no spans will be emitted —
> the script warns when it patches a workload that runs a published registry
> image without SDK support. Use `make kind-local-image` to run a current
> build.

Typical development flow therefore is:

```bash
make kind-from-local-folders        # builds, loads, installs in one step
make kind-observability-on
```

Or, to swap the image into an already-running cluster after further changes:

```bash
kind load docker-image odg-core:<tag> --name odg-local   # from your odg-core build
make kind-local-image TAG=<tag>
make kind-observability-on
```

For ODG processes running on your Mac (outside KinD), point them at the
forwarded collector endpoint: `eval $(make kind-otlp-env)`.

### What observability deploys from where

| Component | Comes from |
|---|---|
| OpenSearch + OpenSearch Dashboards | raw manifests in this repo: `local-setup/kind/telemetry/` |
| Network policies for the above | same folder (`networkpolicies.yaml`) |
| Prometheus operator, Prometheus, kube-state-metrics, Perses | `odg-observability/charts/prometheus-operator` |
| OTel collector, metrics-operator | `odg-observability/charts/telemetry` |

The OTel collector ships the logs of all pods in the `odg` namespace to the
in-cluster OpenSearch (delivery-dashboard and delivery-db are excluded in the
chart — too noisy) and accepts OTLP trace/metric pushes from the patched ODG
workloads. Prometheus scrapes the collector and kube-state-metrics. Perses
serves the dashboards, backed by Prometheus.

### Endpoints on localhost

After `make kind-observability-on` finishes, these port-forwards are running:

| URL | What |
|---|---|
| http://localhost:8080 | Perses (Dashboards → odg) |
| http://localhost:9090 | Prometheus UI |
| http://localhost:5601 | OpenSearch Dashboards (Discover → `logs-otel-v1`, `traces-otel-v1`; Observability → Trace Analytics) |
| grpc://localhost:4317 | OTLP endpoint — push traces/metrics from apps on your Mac |

The port-forwards restart themselves on drops (pod restart, laptop sleep).
They stop on their own when the cluster is gone — after 3 failed connection
checks in a row the loop exits, so nothing keeps running after
`make kind-down`, a reboot, or a deleted kubeconfig. To bring them back after
a reboot, rerun `make kind-observability-on` (fast when everything is warm).
Logs: `/tmp/pf-*.log`.

### Removal

There is no separate off-switch. The stack lives entirely inside the KinD
cluster, so `make kind-down` removes everything. OpenSearch data itself sits
on a PVC inside the cluster and is removed together with it.

## AI agent skill (odg-kind-cluster)

This repository ships a skill for coding agents that implement the
[Agent Skills specification](https://agentskills.io/specification). It lives
at [`.claude/skills/odg-kind-cluster/`](../.claude/skills/odg-kind-cluster/SKILL.md)
and guides the agent through creating, re-creating and verifying the local
KinD cluster, testing local odg-core builds, and enabling the observability
stack. Agents that read the `.claude/skills/` convention (e.g. Claude Code)
discover it automatically.

Other agents discover skills via the user skills directory (e.g.
[pi](https://github.com/badlogic/pi-mono) reads `~/.agents/skills/`). To make
the skill available to them — in this repository as well as in other
repositories like odg-core or odg-observability — symlink it there, run from
the repository root:

```bash
mkdir -p ~/.agents/skills
ln -sfn "$PWD/.claude/skills/odg-kind-cluster" ~/.agents/skills/odg-kind-cluster
```

The symlink resolves to the checked-out file, so the skill always stays in
sync with this repository.
