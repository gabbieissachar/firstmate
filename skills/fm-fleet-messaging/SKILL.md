---
name: fm-fleet-messaging
description: Use fm-who and fm-ask for durable Firstmate fleet messaging to big-boss, leader-*, firstmate, secondmate, scout, and crewmate roles.
---

# Firstmate fleet messaging

Use `fm-who <role>` to resolve a Firstmate role and inspect its durable home and live identity.

Use `fm-ask <role> -- "<request>"` to send a durable request. Use `fm-ask status <request-id>` or `fm-ask wait <request-id>` to follow it.

Do not use Claude `SendMessage` for Firstmate roles. SendMessage addresses harness peers and does not provide the durable Firstmate inbox and recovery semantics. If a fleet role appears as a SendMessage recipient, redirect it to `fm-ask`.
