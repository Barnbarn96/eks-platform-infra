# ADR-001: Ephemeral lab environment and project scope

**Status:** Proposed   **Date:** 2026-12-19

## Context

I want hands-on evidence of operating a production-shaped EKS platform:
upgrading it, draining and replacing nodes, rolling back bad deploys, and
breaking it on purpose and writing up what happened. Building the platform is
only the means to that.

The budget is personal: under US$50 for the whole project. The EKS control
plane (~US$0.10/hr), the NAT gateway (~US$0.045/hr) and the nodes bill by the
hour whether or not anyone is using them, so a cluster left running 24/7 would
cost roughly US$150–200 a month before any traffic.

## Decision

- **The cluster exists only during work sessions.** `up.sh` builds it,
  `down.sh` destroys it at the end of every session, and `leak-check.sh` must
  pass (fail closed) before I stop.
- **Everything rebuilds from code.** `terraform apply` plus an ArgoCD sync must
  produce the full platform with no console clicks. If I fixed something in the
  console, it isn't fixed.
- **Only near-free, long-lived resources stay up**, in `bootstrap/`, which has
  its own local state: the S3 state bucket, the budget and its alerts, the EC2
  Spot service-linked role, and the ECR repositories (images must outlive the
  cluster so the next session deploys the same tags).
- **One dedicated AWS account, region us-east-1.** Every resource is tagged
  `project=eks-lab` so a leak is easy to find.
- **Data is disposable.** Postgres runs in the cluster and its volume is deleted
  at teardown. Nothing in this lab is worth backing up.

## Out of scope

| Out | Why |
|---|---|
| Multi-account / multi-region, separate dev/staging/prod | Changes nothing about operating one cluster; multiplies cost |
| Service mesh | A large topic of its own; two services don't need it |
| Multi-tenant RBAC, SSO for ArgoCD | One user. Access entries for admins are enough |
| Custom domain and TLS | The ALB's DNS name over HTTP is enough to trace a request; access is limited to my IP with `inbound-cidrs` |
| CI that builds and deploys images | Not new to me and teaches nothing about operating Kubernetes; images are built by hand |
| NAT gateway per AZ | Doubles the biggest fixed cost for an availability gain I won't test |
| Compliance controls, 24/7 running | Not what this project is evidence of |

## Alternatives considered

- **An always-on cluster.** The most realistic option, but ~US$150–200/month
  would blow the budget within a few weeks.
- **KIND or minikube only.** Free, but there are no real nodes, ALBs, EBS
  volumes, IAM or spot interruptions, which are exactly the things I want to
  operate.
- **EKS Auto Mode.** AWS runs the nodes, Karpenter and the core add-ons. That
  removes most of what I want to practise: upgrading add-ons in the right order,
  node lifecycle, Karpenter's behaviour.
- **A managed sandbox or course lab.** No ownership of the design, and nothing
  of my own to show afterwards.

## Consequences (incl. what production would do differently)

**Positive**
- Rebuilding from zero every session keeps the IaC honest: anything not in code
  breaks the next `up.sh`.
- Cost stays at a few dollars per session.
- Teardown is its own lesson: controller-created resources (ALBs, EBS volumes)
  have to be deleted in order or they leak, and the check that proves nothing
  leaked has to fail closed (PM-002).

**Negative**
- Spin-up takes about 20–25 minutes of every session.
- There is no long-running history: no slow drift, no real traffic patterns, no
  certificate or node expiry happening on its own. Failures are ones I inject.
- Anything account-wide that a console would create on first use (like the
  Spot service-linked role in PM-001) has to be found and codified.

**Production would differ:** long-lived clusters per environment in separate
accounts, changes through CI with approvals and change windows, RDS instead of
in-cluster Postgres, a NAT gateway per AZ, a real domain with TLS, and SSO-backed
access instead of a single admin.
