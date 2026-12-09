---
title: Avantra Service Cloud contact-centre playbook (Avantra internal)
source_url: https://www.salesforce.com/service/
trust: AvantraInternal
products: salesforce-service-cloud
demonstration_data: true
tags: playbook
---

# Avantra Service Cloud contact-centre playbook (Avantra internal)

> Demonstration playbook written by Avantra for discovery. To be validated by the Avantra Salesforce practice.

## Discovery: the five questions that size a contact centre

1. How many agents and supervisors, and how many work for outsourcers?
2. How many interactions a year, split by channel? (A centre with ~5 million interactions a year is a large-data-volume design.)
3. Which telephony platform is used today and when does its contract end?
4. Which intents are repetitive enough for AI agents (order status, password reset, appointment changes)?
5. Which systems must agents see in the case (billing, orders, ERP)?

## Typical target architecture

- Service Cloud for cases, routing, knowledge and the agent console.
- Service Cloud Voice (or partner telephony) so calls and cases live in one console.
- Digital Engagement for chat and WhatsApp; Experience Cloud for the self-service portal.
- Agentforce for Service for AI self-service and agent assist, grounded on knowledge.
- Archive and storage plan when volumes reach millions of records a year.

## Large data volumes (millions of interactions)

- Keep only open and recent cases in the hot data set; archive the rest with retention rules.
- Avoid one record per IVR event; store call summaries on the case and transcripts in archive storage.
- Use skinny reports and selective filters; review sharing rules for large queues.

## Measures of success

- Average handle time, first-contact resolution, CSAT, backlog age, AI deflection and containment rate.
