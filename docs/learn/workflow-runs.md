# WorkflowRuns: building images on OpenRiti

A `WorkflowRun` triggers a `ClusterWorkflow` (checked out via
`kubectl explain workflowrun.spec`):

```yaml
spec:
  workflow:            # required
    kind: ClusterWorkflow   # or Workflow
    name: dockerfile-builder
    parameters: {...}       # validated against the ClusterWorkflow's openAPIV3Schema
  ttlAfterCompletion: 24h   # optional
```

Status (`kubectl get workflowrun <name> -o json | jq .status`):
`conditions`, `tasks[]` (per-step `name`/`phase`:
Pending/Running/Succeeded/Failed), `resources[]` (created objects),
`runReference` (the Argo Workflow), `startedAt`/`completedAt`.
Measured condition shape: `WorkflowCompleted` (False/`WorkflowPending`
while running; False/`WorkflowFailed` on failure), `WorkflowRunning`,
and on success a dedicated `WorkflowSucceeded` condition with
status `True`. Poll for that, not for a `Ready` condition. Right after
`kubectl apply` `.status` can be empty, so poll with `[]?` guards in jq.

Timing (measured): cold build ~7 min (base image pull), warm ~1.5 min.

## Argo Workflows image

The workflow plane chart (1.3.5) defaults to Argo Workflows v4.0.8, which still trusts the
compromised eMudhra certificate authorities. The OpenRiti upgrade guide says to pass
`--set argo-workflows.images.tag=v4.0.15`. Both installers (`scripts/install/install.sh` and
`scripts/cluster/install.sh`) do. `helm template` shows the tag on the controller image and on
its `--executor-image`. Test `43-argo-workflows-image.sh` checks every `argoproj` image in
`openchoreo-workflow-plane` and the executor image for v4.0.15 or newer. It compares versions
with the leading `v` removed, because `sort -V` sorts `4.0.15` before any string that starts
with `v`.

## What works

- `paketo-buildpacks-builder` works on amd64 and fails on arm64. Measured in CI on
  2026-12-30 with the sample `/service-python-reading-list` (`scripts/ci/paketo-probe.sh`):
  amd64 succeeded in 171 s; arm64 failed with `/cnb/lifecycle/analyzer: Exec format error`,
  so the lifecycle binary in the builder image is not an arm64 one. On Colima (Apple silicon)
  the run got further and the buildpack detector panicked (`could not parse '0.7' as version`).
  **Use `dockerfile-builder`**, which works on both.
- Working build (measured): public repo
  `https://github.com/openchoreo/sample-workloads`, `appPath:
  /service-go-greeter` (has a Dockerfile + `workload.yaml` descriptor,
  endpoint `greeter-api`, port 9090). Steps: checkout-source,
  build-image, publish-image, generate-workload-cr; build+publish ~60 s.
- A Component with `autoDeploy: true` + `spec.workflow` makes the platform
  deploy the result itself: after the run, Workload `<component>-workload`
  gets an image `host.k3d.internal:10082/<ns>-<proj>-<comp>:v1-<hash>`
  (local registry) and the gateway endpoint answers.

## Gotchas

- WorkflowRun names must be unique; use a new name per run, or delete the
  old run before re-applying.
- NEVER delete `workflows.argoproj.io` objects in `workflows-default`.
  The WorkflowRun then reports `WorkflowFailed` ("Workflow is not found
  in the cluster") even after a good build. Build pods run in namespace
  `workflows-default`; a failed run leaves an Error pod there, which
  breaks `tests/acceptance/00-planes-healthy.sh`. Clean up a failed run
  with `kubectl delete workflowrun <name> -n default`.
- Build parameters live in the ClusterWorkflow's `spec.parameters.
  openAPIV3Schema`; read it with
  `kubectl get clusterworkflow dockerfile-builder -o json | jq .spec.parameters`.