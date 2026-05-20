# Order Processing App — Copilot Instructions

## Repository Purpose
This repo contains a functioning order processing application on Azure + SRE agent grounding (1 skill, 1 knowledge file, 1 inventory).

## Structure
- `skills/azure-reliability-check/SKILL.md` — The only skill. Azure Advisor reliability check + supplemental ARG queries.
- `knowledge/our-standards.md` — WAF standards uploaded to agent Knowledge Sources.
- `config/inventory.json` — System inventory uploaded to agent Knowledge Sources.
- `app/` — The actual application code (web, API, functions, AKS microservices, DB schemas, infra).
- `onboarding/` — SRE agent setup playbook.

## Application Architecture
Order processing platform: APIM → App Service (web + API) → PostgreSQL + Cosmos DB + Redis + AKS microservices → Service Bus → Function App → Storage + Event Hub → Fabric.

## Deployment
- Subscription: abmir-sub-02
- Resource Group: rg-order-processing-app
- Region: Central US
- All resources in single RG including VNet/subnets/private endpoints.

## Key Design Principle
Azure SRE Agent handles most operations natively (RCA, health, cost, security, AKS kubectl, App Service profiling, etc.). This repo provides:
1. One skill for structured resiliency scoring
2. One knowledge file with organizational standards
3. One inventory file mapping the system
Everything else relies on the agent's built-in capabilities.
