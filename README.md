# Evidence for opencost/opencost-ui#355

Eight filters in the report builder make the report fail with HTTP 400, because the UI sends names that OpenCost does not know. This folder records what the UI sends and what a running OpenCost 1.122.0 answers, with the UI at `main` and on the pull request's branch.

`ui-requests.mjs` bundles the UI's own report and suggestion code from a checkout and runs it in Node. It takes each filter from the picker's option list and lets that code build the request. No filter name sent to OpenCost is typed into the script.

## Result

Before: `main` at `6f832194`. After: commit `4ca7004a`.

| Filter, value typed | Sent before | Sent after | Report before | Report after |
|---|---|---|---|---|
| Controller `web` | `controller:"web"` | `controllerName:"web"` | 400 | the `web` pod |
| Deployment `web` | `deployment:"web"` | `controllerKind:"deployment"+controllerName:"web"` | 400 | the `web` pod |
| StatefulSet `db` | `statefulset:"db"` | `controllerKind:"statefulset"+controllerName:"db"` | 400 | `db-0` |
| DaemonSet `agent` | `daemonset:"agent"` | `controllerKind:"daemonset"+controllerName:"agent"` | 400 | the `agent` pod |
| Job `import` | `job:"import"` | `controllerKind:"job"+controllerName:"import"` | 400 | the `import` pod |
| Service `web` | `service:"web"` | `services:"web"` | 400 | the `web` pod |
| Label `app.kubernetes.io/name` `shop` | `label:app.kubernetes.io/name:"shop"` | `label[app.kubernetes.io/name]:"shop"` | 400 | the `web` pod |
| Cloud cost Item `x` | `item:"x"` | `providerID:"x"` | 400 | 200, no rows (there is no cloud cost data) |

`web-2`, a second Deployment with a similar name, is in none of the reports for the filters in this table. The Namespace and cloud cost Service filters, which already worked, answer 200 both times.

Suggestions while typing the value:

| Filter | Before | After |
|---|---|---|
| Controller | `web`, `web-2` | `web`, `web-2` |
| Deployment | none | `web`, `web-2` |
| StatefulSet, DaemonSet, Job | none | `db`, `agent`, `import` |
| Label | none | `shop`, `shop-2` |
| Service | no request | no request |
| Cloud cost Item | no request | request answers 200, nothing to suggest |

| File | What it is |
|---|---|
| `before/result.txt`, `after/result.txt` | UI commit, image, and for each filter what was sent and what came back |
| `before/requests.json`, `after/requests.json` | Every request and reply. Allocation replies are cut down to each pod's controller kind, controller and services |
| `reproduce.sh`, `demo.yaml`, `ui-requests.mjs` | Runs it again |

Screenshots of the report page: [before](https://raw.githubusercontent.com/HMetcalfeW/opencost-ui/bb9d2aa0d2dd1732c4d64c4731a4b5ebfe86c7f2/before.png), [after](https://raw.githubusercontent.com/HMetcalfeW/opencost-ui/bb9d2aa0d2dd1732c4d64c4731a4b5ebfe86c7f2/after.png), [suggestions](https://raw.githubusercontent.com/HMetcalfeW/opencost-ui/bb9d2aa0d2dd1732c4d64c4731a4b5ebfe86c7f2/after-suggestions.png).

## Run it yourself

```sh
./reproduce.sh before
./reproduce.sh after
./reproduce.sh clean
```

The script lists what it needs at the top. It writes to `out/`. It was run on macOS with an arm64 kind cluster and Node 26. Each run installs OpenCost again and waits for it to collect data, which takes a few minutes. Pod names differ between runs.

## What is what

- OpenCost, the chart and the UI's code are the real ones. The demo workloads are made up.
- Node takes the place of the browser. The page itself and the UI's web server are not run, and the requests go straight to OpenCost.
- Cloud costs are turned on so that OpenCost answers cloud cost requests. No billing export is configured. This shows that the Item filter's new name is accepted, not that it matches the right items.
- The chart is set to use OpenCost's collector data source instead of a Prometheus.
