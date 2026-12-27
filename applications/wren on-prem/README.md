# wren

The voice-integrated Wren agent UI (sidebar + thread + composer + voice panel),
served by the Python `control_server.py` daemon, stored as a first-class GitOps
application instead of living loose under `~/.local/share/wren-voice/`.

## Layout

```
applications/wren on-prem/
├── config.json                # ApplicationSet input (enabled, namespace, versions)
├── Chart.yaml                 # authoring chart (0.2.0)
├── values.yaml                # authoring values
├── README.md                  # this file
├── files/
│   ├── index.html             # voice-integrated UI (mounted from a ConfigMap)
│   ├── styles.css             # the UI stylesheet (mounted from a ConfigMap)
│   ├── blocks.css             # block-renderer styles (mounted from a ConfigMap)
│   └── voice-panel.css        # voice panel styles (mounted from a ConfigMap)
├── src/
│   ├── control_server.py      # UI + /api + /ws proxy daemon (mounted from a ConfigMap)
│   └── requirements.txt       # aiohttp pin for the image
├── container/
│   └── Dockerfile             # python:3.12-slim + aiohttp, non-root UID 1000
├── templates/                 # the chart
│   ├── configmap-web.yaml     # UI assets + control_server.py
│   ├── deployment-web.yaml    # control_server.py daemon on 8787
│   ├── service-web.yaml
│   └── httproute.yaml         # shared Gateway exposure
└── releases/
    ├── 0.1.0/                 # immutable copy of the original static nginx app
    └── 0.2.0/                 # immutable copy hydrated by the Source Hydrator
```

`releases/<version>/` is the immutable source Argo CD hydrates; the top-level
`Chart.yaml`/`values.yaml` are the authoring copy, matching the `traefik` and
`voice` convention. Bump `version`, `appVersion` and `config.json.versions`
together.

## What runs in-cluster vs. on the host

Wren is two pieces: the UI/control daemon in the cluster and the microphone
loop/voice agent on the Mac host.

| Piece | Where | Why |
| --- | --- | --- |
| `index.html`, `styles.css`, `blocks.css`, `voice-panel.css`, `control_server.py` | **In-cluster** | Mounted from the `wren-config` ConfigMap so the UI and server can change without rebuilding an image. |
| `control_server.py` daemon (8787) | **In-cluster** | Serves the UI, `/api/status`, `/api/toggle`, `/api/refresh`, `/api/audio`, `/healthz`, and proxies `/api/offer` and `/ws` to the host voice agent. |
| `voice_agent.py` audio/agent server (`*:8765`) | **Host (Mac)** | Owns the CoreAudio mic/speaker loop, TCC microphone permission, Ollama/OpenCode backends, and LaunchAgent lifecycle. The pod reaches it through the Colima VM host gateway (`hostAudio.host: 192.168.5.2`, `hostAudio.port: 8765`). |
| `voice-agent-control.sh` (LaunchAgent lifecycle, `launchctl`/`osascript`) | **Host only** | Those commands do not exist in a container; the in-cluster daemon runs with `VOICE_AGENT_CONTROL=disabled` (see below). |
| Route at `wren.promotesudbury.ca` | **In-cluster** | `HTTPRoute` on the shared Gateway, mirroring the voice app. |

### Disabled host controls (`VOICE_AGENT_CONTROL=disabled`)

`control_server.py` normally shells out to `VOICE_DIR/voice-agent-control.sh`
for `status`/`play`/`pause`/`refresh`. In the pod that script and `launchctl`
are absent, so the Deployment sets `VOICE_AGENT_CONTROL=disabled`:

- `_run_ctl` returns success without spawning anything.
- `/api/status` returns the JSON shape the Wren UI expects (`ok`, `listening`,
  `state`, `label`, `pid`, `process_state`, `muted`, `raw`, `rc`). It starts as
  `listening` (the host agent is assumed to be running); `POST /api/toggle`
  flips the daemon's in-memory `listening`/`paused` state so the UI's
  Listen/Listening button behaves coherently without touching the Mac's
  LaunchAgent.
- `POST /api/refresh` is a no-op success (`ok: true`, `restarted: false`); it
  cannot summarize or restart the host's OpenCode session from the pod.
- `/healthz` reports daemon liveness plus `audio_server_reachable` for the host
  agent, and is used for the pod's readiness/liveness probes.

When `VOICE_AGENT_CONTROL` is unset, `control_server.py` behaves exactly as on
the host. The host LaunchAgents remain the running system; the in-cluster
daemon is a proxy/UI front end for them.

## Image

The chart deploys `ghcr.io/global-cloudwork/wren-platform:0.2.0`, built from
`container/Dockerfile` (Python 3.12 + `aiohttp==3.14.5`, UID 1000). The earlier
`ghcr.io/global-cloudwork/voice-platform:0.1.0` image referenced by the voice
app is not published/pullable from GHCR, so Wren carries its own minimal image.

The image must be built and pushed before the pod can start (there is no CI
pipeline):

```bash
cd "applications/wren on-prem"
docker build -f container/Dockerfile -t ghcr.io/global-cloudwork/wren-platform:0.2.0 .
docker push ghcr.io/global-cloudwork/wren-platform:0.2.0
```

Because `control_server.py` and the static assets are also mounted from the
ConfigMap, day-to-day UI/server changes only need a ConfigMap rollout; rebuild
the image only when the base runtime or dependencies change.

## Rendering blocks

A message body is a list of sibling content blocks — never nested. A single
`switch` on each block's `type` maps it to an HTML tag (heading, paragraph,
quote, list, code, body); when no HTML tag fits, the switch hands off to a
renderer. There are two render cases:

| Block | Renderer | Source |
| --- | --- | --- |
| LaTeX | KaTeX | version-pinned CDN |
| Mermaid | Mermaid | version-pinned CDN |

Both libraries load from a version-pinned CDN rather than being vendored.
`files/blocks.css` styles the rendered block types, reusing the design tokens
from `styles.css`.

The CDN is not a preference. The page's assets are embedded in the
`wren-config` ConfigMap, which caps at about 1 MiB; Mermaid's bundle alone is
roughly 2.6 MB, so it cannot be vendored. There is no CSP and no NetworkPolicy,
so CDN egress works. If the CDN is unreachable the page degrades gracefully:
the blocks fall back to plain text instead of failing to render.

### Adding a file

Adding any file to the app takes two edits, because the deployment mounts only
the named files:

1. `templates/configmap-web.yaml` — add the file to the `data:` block.
2. `templates/deployment-web.yaml` — add a `volumeMounts` entry with the
   matching `subPath`.

## Deploying

1. Build and push the image (see above). The pod will stay in `ImagePullBackOff`
   until `ghcr.io/global-cloudwork/wren-platform:0.2.0` exists and the cluster
   can pull it.
2. `config.json` is already `"enabled": true`; the ApplicationSet picks it up
   from `main` and the Source Hydrator renders the chart to `<env>-next`.
3. Promotion for `wren` is declared in `kubernetes/promotion/promotion-strategy.yaml`
   (plus `wren-health` in `kubernetes/argocd/argocd-commit-status.yaml` and the
   `wren` gate in `kubernetes/promotion/dependents-successful-commit-status.yaml`),
   mirroring `traefik`. Without a `PromotionStrategy` the hydrated branch is
   never promoted to `development`, so the Application has nothing to sync.
   The active environment branches must exist and contain the current repo
   layout; if they are stale, seed/reset them from `main` before expecting a
   sync.
4. Verify the pod can reach the host voice agent at `values.hostAudio.host`
   (`192.168.5.2` is the default Colima gateway; confirm with
   `colima ssh --profile rke2 -- ip route` if the VM network differs) and that
   the host `voice_agent.py` is listening on `*:8765`.
5. The shared Gateway terminates TLS only for `argocd.promotesudbury.ca` today.
   Add a listener (and a Certificate) for `wren.promotesudbury.ca`, or reach the
   route over the plain HTTP listener, before the hostname serves HTTPS.
   Browser microphone access (`getUserMedia`) requires a secure origin, so use
   HTTPS (or localhost) for the voice panel in a browser.
