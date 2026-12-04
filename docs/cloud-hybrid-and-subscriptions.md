# Cloud, hybrid processing, and timed access plan

## Purpose and recommendation

Move only the inference work that benefits from a remote GPU to the cloud.
Keep camera/microphone capture, device selection, preview, and output
integration in the Windows app. Offer local processing as the privacy-first,
offline-capable choice, and cloud processing as an explicit opt-in for
supported engines and hardware/network combinations.

Do not build the production service as a frame-by-frame HTTP API or expose
the current worker WebSocket to the public internet. Use WebRTC for the
continuous, low-latency audio/video data plane, with authenticated HTTPS for
activation and session setup. A signaling channel (WebSocket or HTTPS
polling) negotiates WebRTC; it does not carry the video frames.

The requested time-limited, one-use code is best treated initially as a
**prepaid term license**, not an auto-renewing subscription. It can later be
paired with auto-renewal if desired.

## What the repository currently supports

- Engine implementations are isolated behind Dart interfaces and registered
  in `app/lib/app/bootstrap.dart`; `StudioSession` initializes and processes
  engines locally.
- `WorkerIpcClient` is explicitly localhost-only. The Python protocol sends
  PNG frame bytes encoded as base64 JSON. It is suitable for local worker
  control, but inefficient and unsafe as a public-network media protocol.
- `VideoFrame` and `AudioFrame` are uncompressed app-level models. There is
  no cloud session, account, activation, license, payment, or entitlement
  service yet.
- Video currently reaches OBS through Window Capture and OBS Virtual Camera.
  The native virtual-camera provider is not implemented. The virtual
  microphone provider is currently a no-op. Cloud inference will not, by
  itself, solve those Windows device integrations.
- The project currently promises local processing and no cloud uploads.
  Cloud mode therefore needs explicit opt-in, revised privacy disclosures,
  and a clear local-only mode.

See [architecture.md](./architecture.md), [virtual-devices.md](./virtual-devices.md),
and [adding-an-engine.md](./adding-an-engine.md) for the existing behavior.

## GPU hosting and cost

### Recommendation for an initial private beta

Use a **GPU pod/instance rented by the hour**, not a low-cost CPU-only VPS:
the host must have a supported GPU for the selected inference model. Keep the
small control plane (activation, entitlement, signaling, health checks) on a
separate low-cost CPU service. This lets the GPU be stopped when the beta is
not in use and avoids tying payment/authentication uptime to an inference
worker.

Shortlist to price-check before purchase:

1. **RunPod GPU Pods** — a practical first benchmark for on-demand GPU
   instances, with community and secure-cloud offerings. Compare the exact
   GPU, region, disk persistence, and stopped-pod storage charges.
2. **Vast.ai** — include in the price comparison because its marketplace can
   have lower GPU-hour listings. Treat hosts as variable in availability and
   performance; do not send customer media there until host isolation,
   regional location, data handling, and reliability have been assessed.
3. **A dedicated/secure GPU instance from a major cloud provider** — use as
   the higher-reliability comparison, not the default beta choice. Expect
   higher cost and more setup.

### Nigerian provider versus a server physically in Nigeria

These are different requirements. A Nigerian company may resell or manage a
server hosted in Europe or the US; that does not make the media-processing
server Nigeria-located.

For example, [Truehost Nigeria's VPS page](https://truehost.com.ng/vps-hosting/)
currently lists Linux VPS plans from **₦7,657/month** (1 vCPU, 1 GB RAM,
25 GB SSD, 1 TB transfer; the lower displayed effective price requires
three-year billing). Its managed plans explicitly list Europe/US data
centers. This is a plausible low-cost place to host a small API/control
plane, but the listed VPS specs do not include a GPU and are not suitable for
the AI video-inference workload. Verify the billing term, renewal price,
physical server location, and GPU availability with the vendor before
ordering.

I could not verify a generally available, self-serve NVIDIA-GPU VPS
physically located in Nigeria. Local data-center or enterprise GPU hosting
may be available by quote, but it needs direct confirmation of the actual
GPU, location, bandwidth, and service terms. If data residency or minimum
network latency requires the GPU to be inside Nigeria, request written
quotes from local data-center operators for a dedicated GPU server or
colocation; do not assume an ordinary Nigerian VPS provides this. Otherwise,
compare a GPU region with measured good connectivity to the expected users
(potentially nearby Europe) and benchmark real end-to-end media latency
from Nigerian ISPs.

There is no defensible "cheapest current VPS" figure in this document:
provider pricing pages were not reachable for live verification during this
research session, and GPU prices vary by model, region, host class,
availability, and storage. Treat marketplace listings as quotes to verify,
not stable published prices. Before buying, record the checkout price and
the following in a cost sheet:

- GPU model and VRAM, CPU/RAM, region, hourly price, and whether the rate is
  interruptible or guaranteed.
- Persistent volume cost while the pod is stopped, image/model storage,
  snapshots, and any minimum billing period.
- Included egress, additional egress price, public IPv4, load balancer,
  TURN relay, and control-plane costs.
- Whether a stopped instance retains its GPU reservation or must be
  reprovisioned, and the measured cold-start/model-load time.

Official pricing starting points (recheck immediately before deployment):

- [Truehost Nigeria VPS plans](https://truehost.com.ng/vps-hosting/)
- [RunPod Pods pricing](https://www.runpod.io/gpu-instance/pricing)
- [RunPod documentation](https://docs.runpod.io/pods/overview)
- [Vast.ai pricing](https://vast.ai/pricing)
- [Vultr GPU pricing](https://www.vultr.com/pricing/)
- [AWS EC2 On-Demand pricing](https://aws.amazon.com/ec2/pricing/on-demand/)

Use these planning scenarios to reason about burn rate, not as provider
quotes. They show GPU compute only; storage, networking, taxes, and the
control plane are extra.

| GPU rate assumption | 120 GPU-hours/month (4 h/day) | 240 GPU-hours/month (8 h/day) | 730 GPU-hours/month (always on) |
|---:|---:|---:|---:|
| $0.30/hour | $36 | $72 | $219 |
| $0.60/hour | $72 | $144 | $438 |
| $1.00/hour | $120 | $240 | $730 |

Formula: `monthly GPU compute = GPU hourly rate × billable GPU hours`.
For example, 100 user-hours on a $0.60/hour GPU would be $60 in raw GPU
compute before overhead. It is not safe to infer how many concurrent users a
GPU supports from the model name alone: benchmark the real model, resolution,
frame rate, audio path, and memory use. Include an overload test and reserve
headroom before selling capacity.

For the first prototype, put a strict monthly spend cap and provider budget
alert in place. Start/stop manually or on a schedule while testing. Do not
promise instant availability if the pod is stopped: provisioning, model
loading, and warm-up can add a substantial wait. Production may need a warm
GPU pool, which has an idle cost.

## Local versus cloud: user-facing policy

| Use local when… | Use cloud when… |
|---|---|
| The required model is installed and meets the app's measured latency/FPS target. | The user opts in and their device cannot meet the target, or the required supported model is cloud-only. |
| The user is offline, wants camera/audio to stay on-device, or has a metered/poor connection. | The user has stable, low-latency broadband and accepts sending live camera/audio to the selected processing region. |
| Effects are inexpensive DSP or local inference is fast enough. | A tested GPU-hosted model materially improves quality/performance and the service has capacity. |

Recommended hybrid defaults:

1. Capture camera and microphone locally in all modes.
2. Run inexpensive motion tracking locally where it meets quality and
   performance targets; do not upload raw audio if only local voice DSP is
   selected.
3. Let the user choose **Local**, **Cloud**, or **Ask me**. In Ask me mode,
   suggest cloud only after a short local benchmark or when a required model
   is missing. Do not silently upload media or silently change processing
   location.
4. Route the avatar/lip-sync stage to cloud only when the user explicitly
   selects it and the chosen engine is implemented and benchmarked there.
   Keep voice processing local by default; make cloud voice a separate
   explicit consent choice because audio is particularly sensitive.
5. Test connection quality before a cloud call. If latency, packet loss, or
   GPU capacity is unacceptable, offer a clear choice to stop or restart
   locally. Do not switch a live call back and forth automatically.
6. If local inference is unavailable and cloud access is offline/expired,
   explain the limitation and keep non-inference app features available
   where licensing permits.

A mode switch during a call can interrupt the stream. Initially select the
mode before Start and apply changes after Stop/Start. Later, add a deliberate
handoff only after measuring and testing transition behavior.

## Proposed service architecture

```text
Windows app
  ├─ Local capture, preview, device selection, and OBS/window output
  ├─ HTTPS: redeem code, refresh entitlement, request cloud session
  ├─ Signaling: exchange WebRTC session description/ICE candidates
  └─ WebRTC: encrypted live media to/from inference service

Control plane (CPU)
  ├─ One-time code redemption and device/session authorization
  ├─ Entitlement and usage policy
  ├─ WebRTC signaling and short-lived session credentials
  └─ Health, rate limits, spend limits, and minimal operational logs

GPU data plane
  ├─ Authenticated WebRTC media gateway
  ├─ Per-session bounded queues and frame/audio processing
  ├─ Selected inference worker(s), pinned to a compatible GPU
  └─ Encoded return tracks; no recording by default
```

Use WebRTC media tracks (video codec such as H.264/VP8 and Opus audio,
validated against Windows client support), congestion control, timestamps,
jitter buffering, and a TURN relay fallback. Keep signaling and media
credentials short-lived. Prefer direct client-to-GPU media when network
topology permits; account for TURN relay bandwidth because it can add both
latency and significant egress cost.

Do not force a network session into a naive one-RPC-per-frame
`AvatarEngine.process()` implementation. Add a session-oriented cloud
transport boundary that can apply backpressure, preserve frame timestamps,
drop stale frames, report connection/latency state, and close all remote
resources on Stop. The existing localhost worker protocol may remain for
local inference.

## One-time code and timed access design

### Suggested purchase and redemption flow

1. The future website sells a one-month, six-month, or twelve-month term
   through a hosted payment checkout. The payment system's signed webhook,
   not a browser redirect, confirms payment.
2. The backend creates one cryptographically random, single-use activation
   code for the paid order. Store only a keyed hash of the code; show/send
   the plaintext code once through the chosen delivery channel. Never put a
   provider API key or a permanent service secret in the app.
3. On redemption, the app sends the code over TLS. The backend atomically
   marks it redeemed, binds the entitlement to a device registration, and
   returns a short-lived access token plus a revocable device refresh
   credential. A code is not itself a reusable session credential.
4. Set `starts_at` at successful redemption and `expires_at` from the
   purchased term. This is the recommended default so users do not lose time
   before they install the app. Make the start rule explicit on the
   checkout/activation screen.
5. The app stores the refresh credential in Windows Credential Manager or
   another OS-provided secure store. It checks entitlement at activation,
   before cloud sessions, and periodically. The backend enforces expiry,
   device limits, revocation, plan features, and cloud usage regardless of
   client behavior.
6. On expiry, prevent starting new paid/local features according to the
   selected product policy, stop any active cloud session, and explain how
   to renew or redeem a new code. Do not delete user avatars, settings, or
   recordings on expiry.

### Security and policy requirements

- Use high-entropy codes, one-time atomic redemption, expiration/revocation,
  attempt throttling, and abuse monitoring. Do not store plaintext codes.
- Device binding should have a documented device-count and reactivation
  policy. Avoid relying on an easily spoofed hardware identifier as the
  only control.
- Verify payment webhooks, handle refunds/chargebacks, and make fulfillment
  idempotent. Do not grant a term from a client-supplied "payment success"
  message.
- Use short-lived access tokens and rotating/revocable refresh credentials.
  Never trust the desktop UI to enforce cloud entitlements; the API and GPU
  session gateway must enforce them.
- An offline desktop program cannot be made tamper-proof. If local features
  must stop after expiry, it needs periodic online verification and a
  clearly disclosed offline grace period. A signed cached entitlement can
  enable temporary offline use, but expiration cannot be guaranteed to the
  minute while the device is disconnected or its clock is manipulated.
- Decide and disclose whether users need internet for local mode/license
  checks, how long offline grace lasts, how many devices are allowed, and
  what happens after a refund or lost device. Seek jurisdiction-specific
  advice for consumer renewals, cancellation, privacy, and tax.

### Keep the price and infrastructure sustainable

The term code controls access duration; it should not imply unlimited cloud
GPU usage. Define separate plan entitlements such as monthly cloud minutes,
maximum resolution/FPS, concurrent sessions, and fair-use limits. Measure
actual GPU-seconds and egress by session, then set prices with a margin for
idle capacity, TURN, payment fees, support, and taxes. Enforce quotas on the
server. Local use can be included in the term without incurring GPU compute,
subject to the product's online/offline license policy.

## Implementation plan and exit criteria

### Phase 0 — validate the use case and non-cloud output

- Choose the first live inference engine only after checking its actual
  streaming API, license, weights, memory, and measured latency. Do not base
  a cloud launch on an engine that currently reports `NotImplementedError`.
- Measure local baseline latency/FPS and camera/audio behavior at the target
  resolution. Define acceptable end-to-end latency and quality before
  renting production capacity.
- Confirm the beta output path: initially use app preview plus OBS Window
  Capture if that meets the demo need. Track virtual microphone/native
  virtual camera as separate work; do not imply cloud processing implements
  them.
- **Exit:** a documented target engine and measurable acceptance thresholds.

### Parallel workstream — native camera and microphone output

This is an app/device integration requirement, separate from choosing a
cloud host. Cloud inference returns processed media; it does not register
Windows capture devices for other applications.

- The camera output side is implemented: `MoonlightVirtualCameraProvider`
  writes to `native/moonlight-vcam/` (a user-mode x64 DirectShow filter,
  registered per user or by the installer). Keep OBS Window Capture as the
  supported fallback and sign the filter for distribution.
- Replace the current no-op virtual-microphone provider with a real Windows
  audio render/routing implementation behind
  `VirtualMicrophoneProvider` (for example WASAPI/COM or a supported virtual
  audio device approach). Do not report success until the selected output is
  visible as a microphone device in target calling apps.
- Test install/uninstall, device enumeration, format negotiation, start/stop,
  sustained real-time audio/video, device loss/reconnect, cleanup, and
  compatibility with OBS plus at least one calling app.
- **Exit:** a calling app can select and receive the processed camera and
  microphone without requiring the user to capture the Moonlight window or
  manually route audio. Keep fallback behavior documented until this is
  verified.

### Phase 1 — media transport proof of concept

- Prototype Windows Flutter WebRTC client ↔ one GPU host using a simple,
  clearly labeled test transform before integrating the full AI engine.
- Verify camera and microphone negotiation, returned tracks, audio/video
  sync, reconnect behavior, frame dropping under load, NAT traversal, and
  TURN fallback.
- Test on representative home networks and Windows machines. Record
  end-to-end latency, packet loss, bitrate, GPU utilization, memory, startup
  time, and egress. Never record test media without explicit consent.
- **Exit:** a repeatable end-to-end call meets the agreed latency/quality
  target on a defined network profile, with cost per session measured.

### Phase 2 — private cloud inference service

- Implement the session-oriented cloud transport and server-side media
  gateway. Authenticate every session and bind it to a live entitlement.
- Integrate one real streaming inference engine, use bounded queues, drop
  stale frames, enforce per-session resource limits, and shut sessions down
  cleanly.
- Keep media processing and worker traffic on private interfaces. Add
  TLS/WebRTC encryption, firewall rules, secret management, health checks,
  rate limits, spend alerts, and a no-recording default.
- **Exit:** private beta users can connect, process media, disconnect, and
  recover from errors without leaked workers or unbounded latency/cost.

### Phase 3 — licensing and payment fulfillment

- Build a minimal entitlement API and data model for orders, code hashes,
  plan terms, redemptions, devices, entitlements, sessions, usage, and
  revocations.
- Implement hosted checkout and verified payment webhooks when the website
  and payment provider are selected. Add a protected operator workflow for
  refunds, reissue, and support.
- Add app activation, secure token storage, expiry display, redemption
  errors, renewal instructions, and session-start entitlement checks.
- Add automated tests for duplicate redemption, races, expiry boundaries,
  refund/revocation, device limits, clock skew, and API outage behavior.
- **Exit:** a real paid order creates exactly one usable entitlement and
  cannot be redeemed or extended through client-side manipulation.

### Phase 4 — hybrid routing and user controls

- Add explicit Local/Cloud/Ask me choice, capability labels, network check,
  cloud consent, estimated data-use disclosure, connection status, and
  mode-specific errors.
- Keep local processing as the default. Make no automatic media upload,
  cloud voice, or live mode switch without consent.
- Add an option to restart locally after a cloud failure. Only implement
  automatic fallback if the user opts in and transition behavior is tested.
- **Exit:** users can identify where processing happens and keep using
  supported local features when offline.

### Phase 5 — capacity, privacy, and commercial rollout

- Load-test one GPU at increasing concurrency using the real engine; derive
  a conservative per-GPU session limit, not a marketing estimate.
- Add queue/capacity management, warm-pool policy, autoscaling only after
  cold-start and demand data, quota accounting, abuse controls, and
  operational dashboards.
- Publish retention, region, subprocessors, deletion, incident, and support
  policies. Confirm provider terms permit this workload and processing of
  customer media.
- Roll out by invite; review GPU cost per paid cloud minute and gross margin
  before offering broader plans.
- **Exit:** load, failure, cost, privacy, and support objectives are met in
  a staged rollout.

## Decisions to make before implementation

1. Is cloud inference an optional paid tier, or is all app use blocked after
   a paid term expires? Recommendation: make the paid entitlement explicit,
   but decide whether local basic features remain usable after expiry.
2. Should the term begin at purchase or first code redemption? Recommendation:
   first redemption.
3. What device limit and offline grace period are acceptable?
4. What first engine/model, target resolution/FPS, latency ceiling, and
   launch region should the beta support?
5. Should cloud access be capped by minutes in addition to the one-, six-,
   and twelve-month term? Recommendation: yes, until GPU cost per user is
   measured.
6. Which payment provider and code-delivery channel will the future website
   use?
7. Is the first deployment allowed to use a marketplace GPU host, or should
   customer media stay on a dedicated/secure-cloud host even at a higher
   price?
8. Does the cloud GPU have to be physically located in Nigeria, or is a
   nearby tested region acceptable?
