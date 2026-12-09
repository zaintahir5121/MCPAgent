using 'main.bicep'

param env = 'prod'
param location = 'southeastasia'
param image = 'acravantrashared.azurecr.io/avantra-agent:latest'   // set by the CI/CD pipeline
param acrName = 'acravantrashared'
param acrResourceGroup = 'rg-avantraagent-shared'
param sqlAdminGroupObjectId = '00000000-0000-0000-0000-000000000000'   // Entra ID group for SQL admins
param sqlAdminGroupName = 'sg-avantraagent-sql-admins'
