# dd-agent-vm-example

A minimal example for "spin up a vanilla [DD](https://github.com/devopsdefender/dd) agent VM on a tdx2-style libvirt host." Fork it, change the names, ship.

Two pieces:

1. **`scripts/provision-vm.sh`** — defines a single libvirt domain `dd-local-<NAME>` whose boot chain is the standard DD agent stack (mount-data, podman-static, podman-bootstrap, cloudflared, ttyd, dd-agent) and *nothing else*. Anything you want on the agent ships at runtime via `dd-deploy`.
2. **`.github/actions/deploy-workload`** — a composite action a downstream workload repo calls to bake its `workload.json.tmpl` and ship it. Hides the `dd-deploy` plumbing in ~10 caller-side lines.

## Provision an agent VM

Prerequisites:

- A libvirt host (e.g. `tdx2`) with the `easyenclave-local` base image and base domain already defined (the same host setup the existing `dd-local-preview` / `dd-local-prod` VMs use).
- The [`devopsdefender/dd`](https://github.com/devopsdefender/dd) repo checked out at `$DD_REPO_PATH` (default `~/src/dd`). The script reads its boot-chain workloads from there read-only.
- An Intel Trust Authority API key.

```bash
export DD_ITA_API_KEY="$(cat ~/.secrets/ita_api_key)"
./scripts/provision-vm.sh --cp-url https://app.devopsdefender.com --name agent
virsh start dd-local-agent
virsh console dd-local-agent   # watch boot, Ctrl-] to exit
```

The script defines the domain but does **not** start it — `virsh start` and `virsh shutdown` are operator decisions.

## Deploy a workload to the agent

In your workload repo's `.github/workflows/deploy.yml`:

```yaml
permissions:
  contents: read
  id-token: write

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: posix4e/dd-agent-vm-example/.github/actions/deploy-workload@main
        with:
          workload-tmpl: workload.json.tmpl
          cp-url: https://app.devopsdefender.com
          vm-name: dd-local-agent
        env:
          # Any ${VAR} referenced in your workload-tmpl
          MY_SECRET: ${{ secrets.MY_SECRET }}
```

See [`.github/actions/deploy-workload/README.md`](.github/actions/deploy-workload/README.md) for the full input list.

## Caveat: public ingress

Per-workload public ingress (e.g. `myapp.<agent-host>`) is **boot-time only** in DD today. Workloads delivered at runtime via `dd-deploy` reach the world only through the agent's own ingress. For an always-on, externally-reachable workload, fork this repo and add a bake step for your `workload.json.tmpl` to `build_config_iso` in the script — the surrounding plumbing is already there.

## License

MIT
