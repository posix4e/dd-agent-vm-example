# deploy-workload

A composite GitHub Action that ships a DD workload to a running agent in
one step. Hides the `devopsdefender/dd` checkout, the `envsubst`+`jq` bake
dance, and the underlying `dd-deploy` composite so caller workflows can
stay short.

## Usage

```yaml
permissions:
  contents: read
  id-token: write   # required for the OIDC mint inside dd-deploy

steps:
  - uses: actions/checkout@v4
  - uses: posix4e/dd-agent-vm-example/.github/actions/deploy-workload@main
    with:
      workload-tmpl: workload.json.tmpl
      cp-url: https://app.devopsdefender.com
      vm-name: dd-local-rec
      app-name: dd-hyperliquid-recorder    # optional sanity check
    env:
      # Any ${VAR} referenced in your workload-tmpl. Composite actions
      # forward the caller's `env:` automatically.
      DD_ITA_API_KEY: ${{ secrets.DD_ITA_API_KEY }}
```

## Inputs

| name | required | default | description |
| --- | --- | --- | --- |
| `workload-tmpl` | yes | — | Path to the `.json.tmpl` in the caller repo |
| `cp-url` | yes | — | Control-plane URL (e.g. `https://app.devopsdefender.com`) |
| `vm-name` | yes | — | Target agent's `vm_name` as listed on `/api/agents` |
| `app-name` | no | `""` | If set, assert baked `.app_name` equals this value |
| `wait-for-deployment-seconds` | no | `180` | Forwarded to `dd-deploy` |
| `dd-ref` | no | `main` | Git ref of `devopsdefender/dd` to fetch for `dd-deploy` |

## How it works

1. Checks out `devopsdefender/dd@<dd-ref>` into `.dd-deploy-src/`.
2. Renders the caller's `workload.json.tmpl` with restricted `envsubst`
   (only `${ALL_CAPS}` refs that appear in the template), then jq-filters
   any `KEY=` entries from `.env` so a missing secret becomes a missing
   key rather than a poison empty string.
3. Calls `./.dd-deploy-src/.github/actions/dd-deploy` with the baked JSON.
4. Cleans up the dd checkout and `/tmp/workload.json`.

## Caller responsibilities

- `permissions: id-token: write` on the calling job (the OIDC token is
  minted by `dd-deploy`).
- Forward any `${VAR}` in your template via the `env:` block on the
  `uses:` step. Composite actions inherit that environment.
- The target agent's owner must match the calling repo's `repository_owner`
  in DD's OIDC verifier. See `devopsdefender/dd`'s `/owner` flow for the
  one-time onboarding.
