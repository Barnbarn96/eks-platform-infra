# EKS Production Lab: Project Plan (lean)

> **Purpose:** Close the "no production Kubernetes" gap by running, upgrading and deliberately breaking a production-shaped EKS platform, then documenting it well enough to talk through in an interview.
>
> **What this is not:** a claim of production experience, and not a delivery-pipeline or app-development project. Every task below either produces an interview artifact or is needed for one. Anything else goes in **Optional extras** (§10), which do not count towards done.

---

## 1. Outcomes

| Artifact | Why it matters |
|---|---|
| Terraform for VPC + EKS + IAM, reproducible from zero ✅ | IaC discipline and AWS depth |
| GitOps repo (ArgoCD app-of-apps) for platform add-ons and the demo app ✅ (platform) | How real platform teams run clusters |
| **Upgrade log**: one EKS minor-version upgrade under load | The most common thing production interviewers probe |
| **6 postmortems** (2 done: PM-001, PM-002) | Shows you can talk about incidents in depth |
| Runbooks: spin-up/teardown, node drain, pods stuck Pending, rollback, upgrade | Operational maturity |
| README with architecture diagram + a few short ADRs | Shows you can justify trade-offs |

---

## 2. Guiding principles

1. **Ephemeral by default.** The cluster exists only during work sessions and comes back with `up.sh` + ArgoCD sync, with no console clicks.
2. **Everything as code.** If you did it in the console, it didn't happen.
3. **Ops over build.** The app is a target for operations, not a product. Once it runs on the cluster, stop writing app code.
4. **Write it down the same session.** Postmortems and the upgrade log are written while they're fresh.
5. **Three repos, one concern each.** `eks-platform-infra` is AWS (Terraform). `eks-platform-gitops` is everything that runs in the cluster, including the apps' manifests. `eks-platform-apps` is source code, tests and Dockerfiles, with no Kubernetes YAML. Images are built and pushed **by hand** for now, and you bump image tags in the gitops repo yourself.
6. **Stop planning, start operating.** Change this plan only when something you *did* proves it wrong.
7. **Everything here is your own work.** Ideas are fair game; code and wording from courses, tutorials or interview exercises are not.

---

## 3. Architecture

```mermaid
flowchart TB
  subgraph AWS["AWS account (lab, us-east-1)"]
    subgraph VPC["VPC (2 AZs)"]
      subgraph Public["Public subnets"]
        ALB["ALB (from AWS LB Controller), HTTP"]
        NAT["NAT Gateway (single)"]
      end
      subgraph Private["Private subnets"]
        subgraph EKS["EKS cluster"]
          SYS["Managed node group: system (2x, on-demand, tainted)"]
          KARP["Karpenter-provisioned nodes (spot)"]
          subgraph APP["App namespace (on Karpenter nodes)"]
            WEB["web"]
            ITEMS["items"]
            PG[("Postgres StatefulSet + EBS gp3")]
          end
        end
      end
    end
    SM["Secrets Manager"]
    ECR["ECR (web, items)"]
    S3["S3 (Terraform state)"]
  end

  DEV["You (laptop)"] -->|docker buildx --push| ECR
  DEV -->|commit image tag| GH["GitHub: eks-platform-gitops"]
  GH -->|sync| ARGO["ArgoCD (in cluster)"]
  ARGO --> EKS
  ECR -->|node role pulls| KARP
  User((Internet)) --> ALB --> WEB --> ITEMS --> PG
  ESO["External Secrets"] --> SM
```

**Key design choices (one short ADR each, in your own words):**

- **System node group + Karpenter.** The system group runs ArgoCD, Karpenter, CoreDNS and controllers (Karpenter can't provision the node it runs on). Apps land on Karpenter spot nodes.
- **EKS Pod Identity** for every controller. Be ready to explain how IRSA differs (OIDC token exchange vs the Pod Identity agent), because many production clusters still run IRSA.
- **Postgres in the cluster, not RDS.** It exposes the stateful problems RDS hides (EBS AZ pinning, a node lost with a volume attached). Production would use RDS: backups, Multi-AZ failover, patching, a lifecycle independent of the cluster.
- **Single NAT gateway.** A cost trade-off; production would run one per AZ.
- **No custom domain or TLS.** The ALB's own DNS name over HTTP is enough to trace internet → ALB → target group → pod. Access is limited to your own IP with `inbound-cidrs`, since the app has no authentication. Production would add Route 53, ExternalDNS and ACM or cert-manager.
- **Manual image builds.** CI with GitHub OIDC is something you already understand from work; it adds nothing new about operating Kubernetes.

---

## 4. Repository layout

```
eks-platform-infra/                 # Terraform
├── bootstrap/                      # long-lived: state bucket, budgets, Spot service-linked role, ECR repos
├── envs/lab/                       # the ephemeral environment (S3 backend, use_lockfile = true)
├── modules/
│   ├── network/                    # VPC, subnets, single NAT, S3 gateway endpoint
│   ├── cluster/                    # EKS, access entries, managed add-ons, system node group
│   ├── platform-iam/               # Pod Identity associations
│   └── argocd-bootstrap/           # ArgoCD + root app ONLY
├── scripts/                        # up.sh, down.sh, leak-check.sh
└── docs/                           # adr/, runbooks/, postmortems/, upgrade-log.md

eks-platform-gitops/                # ArgoCD source of truth
├── root-app.yaml
├── argocd-apps/
│   ├── platform/                   # one Application per add-on
│   └── apps/                       # web.yaml, items.yaml (items includes Postgres)
├── platform/                       # Helm values + config for each add-on
└── apps/
    ├── web/                        # Deployment, Service, Ingress, HPA, PDB
    ├── items/                      # Deployment, Service, HPA, PDB, ExternalSecret
    └── postgres/                   # StatefulSet, headless Service, PDB

eks-platform-apps/                  # source, tests, Dockerfiles; CI runs tests only
└── services/{web,items}/
```

**Boundaries:** Terraform installs ArgoCD, the root app and the IAM add-ons need; everything inside the cluster after that is ArgoCD's job. The apps repo only produces images; the only thing you change in the gitops repo for a deploy is an image tag.

---

## 5. Cost and guardrails

| Item | Approx. cost | Notes |
|---|---|---|
| EKS control plane | ~US$0.10/hr (standard support) | Avoid versions in extended support |
| NAT gateway | ~US$0.045/hr + data | One only |
| System nodes (2x t4g.medium) | ~US$0.07/hr total | |
| Karpenter spot nodes | Cents per hour | Capped by NodePool `limits` |
| ALB | ~US$0.02/hr + LCU | Only while an Ingress exists |
| EBS gp3 (Postgres, 10 GB) | Prorated, pennies | `down.sh` deletes the PVC |
| Secrets Manager | US$0.40/secret/month | 1 secret |
| S3 state, ECR | Pennies | ECR lifecycle policy keeps the last 20 images |

**Target total budget:** under US$50. Guardrails already in place: budget alerts at US$10/25/50, `project=eks-lab` default tags, `down.sh` + fail-closed `leak-check.sh` at the end of every session.

---

## 6. Phases

### Done ✅

- **Phase 0, foundations:** state bucket, budget alerts, lab backend, EC2 Spot service-linked role (from PM-001).
- **Phase 1, network and cluster:** VPC across 2 AZs, EKS 1.36, access entries, managed add-ons, tainted system node group, control-plane logging, `up.sh` / `down.sh` / `leak-check.sh`.
- **Phase 2, platform via GitOps:** ArgoCD app-of-apps with sync waves; AWS LB Controller, Karpenter (spot + on-demand fallback, CPU limits, consolidation), External Secrets, metrics-server, kube-prometheus-stack, all on Pod Identity. First clean run 2026-11-21 (PM-001, PM-002).

Still open from these phases:
- [ ] Review ADR-001 (`docs/adr/001-ephemeral-lab-and-scope.md`, drafted 2026-12-19), rewrite anything you don't agree with in your own words, then mark it Accepted
- [ ] Confirm the next Karpenter node comes up as `spot` (PM-001 action item; the Spot role was applied 2026-11-21)
- [ ] Remove the cert-manager Application from the gitops repo (nothing uses it without a domain)

**Learning checkpoints:** VPC CNI and why pods get VPC IPs; access entries vs `aws-auth`; Pod Identity vs IRSA; why sync waves matter; how Karpenter picks instance types.

---

### Phase 3: Workload on the cluster (2 sessions)

A small app: one public service, one backend, one database. That's enough for a service dependency, a stateful component and a real secret. **No more app features after this phase.**

**3a. Finish the app (local, no AWS)**
- [x] `items`: CRUD on Postgres, `/ready` checks the DB, `/health` doesn't, pool closed on SIGTERM
- [x] `web`: calls `items` with a 2s timeout and shows its data; 502/504 error page if `items` fails (no fallback, no retries). Its `/ready` deliberately ignores `items`

**3b. Images (by hand)**
- [ ] `bootstrap/`: ECR repos `web` and `items`, immutable tags, scan on push, lifecycle policy keeping the last 20 images (written; run `terraform apply` in `bootstrap/`)
- [x] Node roles can pull from ECR: the system node group gets `AmazonEC2ContainerRegistryReadOnly` and Karpenter's node role `AmazonEC2ContainerRegistryPullOnly`, both by default from the EKS module
- [ ] Build and push from your laptop (Docker Desktop running), tagged with the apps repo's git short SHA:
  `aws ecr get-login-password --profile eks-lab | docker login --username AWS --password-stdin <acct>.dkr.ecr.us-east-1.amazonaws.com`
  `docker buildx build --platform linux/amd64,linux/arm64 -t <acct>.dkr.ecr.us-east-1.amazonaws.com/<svc>:<sha> --push .`
  (If multi-arch builds are slow, restrict the NodePool to `arm64` and build only `linux/arm64`.)

**3c. Manifests** (`eks-platform-gitops/apps/`, plus `argocd-apps/apps/web.yaml` and `items.yaml`)
- [ ] Postgres: StatefulSet with `volumeClaimTemplate` (gp3), headless Service, requests/limits, probes, pinned image, PDB that blocks voluntary eviction
- [ ] `ExternalSecret` for the Postgres password (Secrets Manager `eks-lab/*`), read by `items` and Postgres
- [ ] `web` and `items`: 2 replicas, requests and limits chosen deliberately (write down why), liveness/readiness/startup probes (**liveness never checks dependencies**), basic `securityContext` (non-root, drop all capabilities)
- [ ] Rolling update settings (`maxSurge`/`maxUnavailable`), `terminationGracePeriodSeconds` + `preStop` sleep so pods drain cleanly behind the ALB
- [ ] `PodDisruptionBudget` and CPU `HorizontalPodAutoscaler` for `web` and `items`
- [ ] `Ingress` for `web` only (`ingressClassName: alb`, internet-facing, HTTP), restricted to your public IP:
  `alb.ingress.kubernetes.io/inbound-cidrs: <your-ip>/32` (find it with `curl -s https://checkip.amazonaws.com`; your laptop's `192.168.x.x` address is not it). The LB controller writes this into the ALB's security group instead of `0.0.0.0/0`, which keeps scanners out of your metrics and stops strangers writing to `items`. If the ALB suddenly times out, check whether your IP changed before anything else. Change it in git, never in the console (the controller overwrites console edits).
- [ ] `up.sh`: print the ALB address at the end (`kubectl get ingress`); it changes every session and takes 2–3 minutes to resolve after deploy
- [ ] `down.sh`: confirm the Ingress → ALB and PVC → EBS steps leave nothing behind (`leak-check.sh` clean)

**Done when:** the ALB URL shows data from `items`, and a rolling deploy of `web` and of `items` causes zero failed requests (`hey` or `k6` running during the deploy).

**Learning checkpoints:** readiness vs liveness when a dependency is down; why EBS pins a pod to one AZ; how nodes pull from ECR with the node role.

---

### Phase 4: Minimum observability (½ session)

- [ ] `ServiceMonitor`s for `web` and `items` so request and error rates show up in Prometheus
- [ ] Use the built-in kube-prometheus-stack dashboards and alert rules (crash-looping pods, NotReady nodes, and so on); read the rules you rely on until you understand them
- [ ] One custom alert from PM-001: on-demand Karpenter nodes present for more than 15 minutes
- [ ] Route Alertmanager to one free channel (email or a Discord/Slack webhook)

**Done when:** an induced failure sends you an alert.

---

### Phase 5: Day-2 operations (2 sessions) ⭐

**5a. The EKS minor-version upgrade** (the most valuable artifact, so do it first)
- [ ] Confirm the target version is available and in standard support (`aws eks describe-cluster-versions`)
- [ ] **Pre-flight:** deprecated/removed API scan (`kubent` or `pluto`), EKS Upgrade Insights, release notes for the target version, add-on and Helm chart compatibility
- [ ] **Order:** Helm add-ons that don't support the target version (**Karpenter especially**; also LB controller, External Secrets, kube-prometheus-stack), each checked against its compatibility matrix and bumped through GitOps → control plane → managed add-ons → system node group (rolling) → Karpenter nodes (drift replaces them) → any remaining Helm add-on bumps
- [ ] All through Terraform/GitOps; load running throughout; record errors and timings in `docs/upgrade-log.md`
- [ ] Write up what you'd do in production: change window, rollback plan, comms

**5b. Drains and Karpenter**
- [ ] `kubectl drain` a Karpenter node under load; confirm PDBs hold and zero requests fail
- [ ] Set a PDB with `minAvailable` equal to the replica count, watch the drain block, and write the "drain is stuck" runbook
- [ ] Drain the Postgres node: its PDB blocks it. Write the planned-database-maintenance runbook (accept downtime, drain, watch EBS detach/reattach, verify `items` recovers)
- [ ] Load up → watch Karpenter provision → remove load → watch consolidation
- [ ] Hit the NodePool `limits`, observe `Pending` pods, and write the "pods stuck Pending" runbook

**5c. Rollback via GitOps**
- [ ] Bump `items` to a broken image tag → observe → `git revert` the tag commit → record time to recover

**Done when:** the upgrade log and runbooks exist and you can explain every step from memory.

---

### Phase 6: Failure drills (2 sessions) ⭐

For each drill: **hypothesis → inject → observe (alerts, dashboards, `kubectl`) → mitigate → postmortem**, time-boxed like a real incident. PM-001 and PM-002 already count, so run these four:

| # | Drill | How to inject | What you should learn |
|---|---|---|---|
| 1 | Bad rollout | Image whose readiness probe fails | How readiness gates traffic, `maxUnavailable`, rollback |
| 2 | Node loss | Terminate a Karpenter (spot) EC2 instance under load | Eviction timing, PDB value, Karpenter replacement, interruption handling |
| 3 | Database node lost | Terminate the EC2 node running Postgres | EBS AZ pinning, detach/attach delays, `items` going unready (not crash-looping), why production uses RDS Multi-AZ |
| 4 | OOMKill | Set `items`' memory limit below real usage | Reading `OOMKilled` / exit 137, requests vs limits |

**Done when:** 6 postmortems exist in `docs/postmortems/`.

---

### Phase 7: Packaging for interviews (1 session)

- [ ] Top-level README: problem, architecture diagram, what it demonstrates, how to run it, cost notes
- [ ] Link the upgrade log and the best 3 postmortems prominently
- [ ] Resume bullets (§9)
- [ ] Five STAR stories, each tied to an artifact: the upgrade; the hardest drill; a design trade-off (Postgres in-cluster vs RDS, or single NAT); a cost decision (PM-001); something that surprised you (PM-002)

---

## 7. Session runbook

**Spin-up (target < 25 min)**
1. `./scripts/up.sh`
2. Wait for the ArgoCD root app to be Synced/Healthy
3. From Phase 3: confirm the ALB URL responds

**Teardown (never skip)**
1. Delete the Ingress → wait for the ALB to disappear (otherwise the VPC destroy hangs on ENIs/security groups)
2. Delete Karpenter `NodePool`s → wait for Karpenter nodes to terminate
3. Delete PVCs → confirm the EBS volumes are released
4. `terraform destroy`
5. `./scripts/leak-check.sh` must exit 0

`down.sh` automates this.

---

## 8. Timeline

| Session | Focus |
|---|---|
| 1 | ADR-001, add ECR repos to `bootstrap/` and apply, finish `web`, push images (all but apply and push done 2026-12-19) |
| 2 | Phase 3c manifests, first deploy, zero-downtime rollout test; Phase 4 |
| 3 | 5a: the upgrade |
| 4 | 5b drains/Karpenter + 5c rollback |
| 5 | Drills 1 and 2 |
| 6 | Drills 3 and 4 |
| 7 | Phase 7 packaging |

**Minimum viable version** if time runs short: Phase 3, the upgrade (5a) and two drills.

---

## 9. Honest resume framing

Under **Projects**, not under your employer:

- *"Built and operated an ephemeral, production-shaped EKS platform (Terraform, ArgoCD, Karpenter, AWS Load Balancer Controller, External Secrets, Prometheus), fully reproducible from code."*
- *"Performed an EKS minor-version upgrade under live load (control plane, managed add-ons, node groups) and documented a repeatable upgrade runbook."*
- *"Ran failure drills (node loss, stateful node loss, bad rollout, OOMKill) and wrote postmortems with detection gaps and remediation, including a silent spot-to-on-demand fallback found in testing."*

Pair it with your real production experience (AWS operations, incident handling, observability): *production operations experience + hands-on Kubernetes operations depth*.

---

## 10. Optional extras (only after Phase 7)

None of these count towards done. They're here so good ideas have a home instead of growing the main plan.

- **CI delivery pipeline:** GitHub Actions OIDC role scoped to ECR, multi-arch build and push, and an automated image-tag commit to the gitops repo (deploy key or fine-grained token)
- **Domain and TLS:** Route 53 zone for `lab.thisisadomain.men` delegated from Cloudflare, ExternalDNS, cert-manager DNS-01 (staging, then production issuers), and an ExternalDNS check in `leak-check.sh`.
- **IRSA for one controller**, to compare it with Pod Identity hands-on
- **Hardening:** default-deny `NetworkPolicy` (needs VPC CNI network policy enabled), read-only root filesystem, `topologySpreadConstraints` across AZs
- **App fault endpoints** (`/leak`, `/cpu`, `/slow`) and a degraded-page fallback in `web`, enabling a slow-dependency drill
- **More observability:** a custom RED dashboard, an SLO on `web`, `postgres-exporter`
- **More drills:** DNS failure (CoreDNS), IAM failure (remove a controller permission), capacity exhaustion, Ingress misconfiguration, Postgres pod killed
- **Triage agent:** point the k8s triage agent at the cluster and replay drills
- **Progressive delivery / chaos:** Argo Rollouts canary, Chaos Mesh, AWS FIS
- `docker-compose.yml` for local development; a third service

---

## 11. Templates

ADR: `docs/adr/000-template.md`. Upgrade log: `docs/upgrade-log.md`.

### Postmortem (`docs/postmortems/NNN-title.md`)

```markdown
# PM-NNN: <short title>

**Date:** YYYY-MM-DD   **Duration:** <detection → recovery>   **Severity:** <S1–S4 if this were prod>

## Summary
## Impact
## Timeline
| Time | Event |
|---|---|
## Root cause
## Detection
## What went well / what was hard
## Action items
## Interview notes
One-paragraph version you'd say out loud.
```

---

## 12. Interview questions this project should let you answer

- A pod is stuck in `Pending`. How do you debug it?
- How do you upgrade an EKS cluster with zero downtime? What can go wrong?
- What happens when a node dies? How long until pods are rescheduled, and why?
- Requests vs limits: how do you size them, and what happens when you get them wrong?
- How do pods get AWS credentials? Compare IRSA and Pod Identity.
- How does traffic get from the internet to your pod on EKS?
- Why would a `kubectl drain` hang?
- How do you roll back a bad deploy with GitOps?
- What does Karpenter do differently from Cluster Autoscaler?
- A dependency is down. What should liveness and readiness probes do?
- What happens to a stateful pod and its volume when its node dies?
- Would you run a database in Kubernetes? When, and when not?
- Tell me about an incident you debugged.

If you can answer each with "here's what happened when I did it," the project has done its job.
