---
title: Service Runbook
tags: [ops, api]
---

# Service Runbook

Operational notes for the API cluster.

## Health Checks

Verify readiness before shifting traffic:

```sh
curl -fsS http://127.0.0.1:8080/healthz
```

- [x] Readiness endpoint enabled
- [ ] Alert threshold tuned

## Escalation

| Tier | Team | SLA |
| --- | --- | --- |
| P1 | core | 15m |
| P2 | data | 2h |

See the [dashboard](https://status.example/api).
