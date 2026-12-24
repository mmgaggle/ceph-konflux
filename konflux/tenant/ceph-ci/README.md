# `ceph/ceph-ci` Read-Only Webhook Overlay

This optional Kustomize overlay installs a **Tekton Triggers** `EventListener` in `ceph-tenant` that listens for GitHub `push` webhooks from `https://github.com/ceph/ceph-ci` (strictly read-only — **no `.tekton/` files, branches, or commits are ever pushed to `ceph/ceph-ci`**).

See [docs/ceph-ci-branches.md](../../../docs/ceph-ci-branches.md) for full usage, manual triggering without webhooks, and publishing into `s3://ceph-packages/ci/<branch>/<short-sha>/` (with automatic 7-day lifecycle expiration).

## Quick Apply

```bash
kubectl create secret generic ceph-ci-webhook-secret \
  -n ceph-tenant \
  --from-literal=secretToken="$(openssl rand -hex 20)"

kubectl apply -k konflux/tenant/ceph-ci
```
