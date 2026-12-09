// AvantraAgent - Azure infrastructure for one environment (dev | qa | prod).
// Deploy: az deployment group create -g rg-avantraagent-<env> -f main.bicep -p @<env>.bicepparam  (see README.md)
// Dev/QA: public endpoints restricted by RBAC. Prod: VNet-integrated Container Apps + private endpoints, public access off.
targetScope = 'resourceGroup'

@allowed(['dev', 'qa', 'prod'])
param env string
param location string = resourceGroup().location
@description('Container image, e.g. acravantra.azurecr.io/avantra-agent:1.4.0')
param image string
@description('Name of the Azure Container Registry holding the image (same subscription).')
param acrName string
param acrResourceGroup string = resourceGroup().name
@description('Entra ID group (object id) that administers Azure SQL.')
param sqlAdminGroupObjectId string
param sqlAdminGroupName string
param chatModel string = 'gpt-4.1-mini'
param chatModelVersion string = '2025-04-14'
param embeddingModel string = 'text-embedding-3-large'
param tags object = { workload: 'avantra-agent', environment: env }

var isProd = env == 'prod'
var suffix = uniqueString(resourceGroup().id)
var name = 'avantraagent-${env}'
var cfg = {
  dev:  { search: 'basic',     replicas: 1, semantic: 'free',     sqlSku: { name: 'S0', tier: 'Standard' },            appMin: 0, appMax: 2, cpu: '0.5', mem: '1Gi', chatTpm: 20, embTpm: 50 }
  qa:   { search: 'basic',     replicas: 1, semantic: 'free',     sqlSku: { name: 'S1', tier: 'Standard' },            appMin: 0, appMax: 3, cpu: '1.0', mem: '2Gi', chatTpm: 50, embTpm: 100 }
  prod: { search: 'standard',  replicas: 2, semantic: 'standard', sqlSku: { name: 'GP_Gen5_2', tier: 'GeneralPurpose' }, appMin: 2, appMax: 6, cpu: '1.0', mem: '2Gi', chatTpm: 200, embTpm: 300 }
}[env]

// ---------------------------------------------------------------- identity & monitoring
resource uami 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${name}'
  location: location
  tags: tags
}

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${name}'
  location: location
  tags: tags
  properties: { sku: { name: 'PerGB2018' }, retentionInDays: isProd ? 90 : 30 }
}

resource appi 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${name}'
  location: location
  tags: tags
  kind: 'web'
  properties: { Application_Type: 'web', WorkspaceResourceId: logs.id }
}

// ---------------------------------------------------------------- network (prod only)
resource vnet 'Microsoft.Network/virtualNetworks@2024-01-01' = if (isProd) {
  name: 'vnet-${name}'
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: ['10.40.0.0/22'] }
    subnets: [
      { name: 'snet-apps', properties: { addressPrefix: '10.40.0.0/23', delegations: [{ name: 'aca', properties: { serviceName: 'Microsoft.App/environments' } }] } }
      { name: 'snet-pe', properties: { addressPrefix: '10.40.2.0/27' } }
    ]
  }
}

// ---------------------------------------------------------------- data & AI
resource kv 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: 'kv-${take(name, 10)}-${take(suffix, 8)}'
  location: location
  tags: tags
  properties: {
    tenantId: tenant().tenantId
    sku: { family: 'A', name: 'standard' }
    enableRbacAuthorization: true
    enableSoftDelete: true
    enablePurgeProtection: isProd ? true : null
    publicNetworkAccess: isProd ? 'Disabled' : 'Enabled'
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: 'st${replace(name, '-', '')}${take(suffix, 6)}'
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    publicNetworkAccess: isProd ? 'Disabled' : 'Enabled'
  }
}

resource sql 'Microsoft.Sql/servers@2023-08-01-preview' = {
  name: 'sql-${name}-${take(suffix, 6)}'
  location: location
  tags: tags
  properties: {
    minimalTlsVersion: '1.2'
    publicNetworkAccess: isProd ? 'Disabled' : 'Enabled'
    administrators: {
      administratorType: 'ActiveDirectory'
      azureADOnlyAuthentication: true
      login: sqlAdminGroupName
      sid: sqlAdminGroupObjectId
      tenantId: tenant().tenantId
      principalType: 'Group'
    }
  }
}

resource sqlAllowAzure 'Microsoft.Sql/servers/firewallRules@2023-08-01-preview' = if (!isProd) {
  parent: sql
  name: 'AllowAzureServices'
  properties: { startIpAddress: '0.0.0.0', endIpAddress: '0.0.0.0' }
}

resource db 'Microsoft.Sql/servers/databases@2023-08-01-preview' = {
  parent: sql
  name: 'avantra-agent'
  location: location
  tags: tags
  sku: cfg.sqlSku
  properties: { zoneRedundant: false, requestedBackupStorageRedundancy: isProd ? 'Zone' : 'Local' }
}

resource search 'Microsoft.Search/searchServices@2024-06-01-preview' = {
  name: 'srch-${name}-${take(suffix, 6)}'
  location: location
  tags: tags
  sku: { name: cfg.search }
  properties: {
    replicaCount: cfg.replicas
    partitionCount: 1
    semanticSearch: cfg.semantic
    authOptions: { aadOrApiKey: { aadAuthFailureMode: 'http401WithBearerChallenge' } }
    publicNetworkAccess: isProd ? 'disabled' : 'enabled'
  }
}

resource openai 'Microsoft.CognitiveServices/accounts@2024-10-01' = {
  name: 'oai-${name}-${take(suffix, 6)}'
  location: location
  tags: tags
  kind: 'OpenAI'
  sku: { name: 'S0' }
  properties: {
    customSubDomainName: 'oai-${name}-${take(suffix, 6)}'
    publicNetworkAccess: isProd ? 'Disabled' : 'Enabled'
  }
}

resource chatDeployment 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: openai
  name: chatModel
  sku: { name: 'GlobalStandard', capacity: cfg.chatTpm }
  properties: { model: { format: 'OpenAI', name: chatModel, version: chatModelVersion } }
}

resource embeddingDeployment 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: openai
  name: embeddingModel
  dependsOn: [chatDeployment]
  sku: { name: 'GlobalStandard', capacity: cfg.embTpm }
  properties: { model: { format: 'OpenAI', name: embeddingModel, version: '1' } }
}

// The app's AI client uses an API key today: keep it in Key Vault, never in app settings.
resource aiKeySecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: kv
  name: 'ai-api-key'
  properties: { value: openai.listKeys().key1 }
}

// ---------------------------------------------------------------- private endpoints (prod)
var privateLinks = [
  { name: 'sql', id: sql.id, group: 'sqlServer', zone: 'privatelink${environment().suffixes.sqlServerHostname}' }
  { name: 'search', id: search.id, group: 'searchService', zone: 'privatelink.search.windows.net' }
  { name: 'openai', id: openai.id, group: 'account', zone: 'privatelink.openai.azure.com' }
  { name: 'kv', id: kv.id, group: 'vault', zone: 'privatelink.vaultcore.azure.net' }
  { name: 'blob', id: storage.id, group: 'blob', zone: 'privatelink.blob.${environment().suffixes.storage}' }
]

resource zones 'Microsoft.Network/privateDnsZones@2020-06-01' = [for pl in privateLinks: if (isProd) {
  name: pl.zone
  location: 'global'
  tags: tags
}]

resource zoneLinks 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = [for (pl, i) in privateLinks: if (isProd) {
  parent: zones[i]
  name: 'link-${name}'
  location: 'global'
  properties: { registrationEnabled: false, virtualNetwork: { id: vnet.id } }
}]

resource endpoints 'Microsoft.Network/privateEndpoints@2024-01-01' = [for (pl, i) in privateLinks: if (isProd) {
  name: 'pe-${pl.name}-${name}'
  location: location
  tags: tags
  properties: {
    subnet: { id: '${vnet.id}/subnets/snet-pe' }
    privateLinkServiceConnections: [{ name: pl.name, properties: { privateLinkServiceId: pl.id, groupIds: [pl.group] } }]
  }
}]

resource endpointDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-01-01' = [for (pl, i) in privateLinks: if (isProd) {
  parent: endpoints[i]
  name: 'default'
  properties: { privateDnsZoneConfigs: [{ name: pl.name, properties: { privateDnsZoneId: zones[i].id } }] }
}]

// ---------------------------------------------------------------- role assignments (managed identity, least privilege)
var roles = {
  searchIndexContributor: '8ebe5a00-799e-43f5-93ac-243d3dce84a7'
  searchServiceContributor: '7ca78c08-252a-4471-8644-bb5ff32d4ba0'
  kvSecretsUser: '4633458b-17de-408a-b874-0445c86b69e6'
  blobContributor: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
  acrPull: '7f951dda-4ed3-4680-a7ca-43fe172d538d'
}
resource raSearchData 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: search
  name: guid(search.id, uami.id, roles.searchIndexContributor)
  properties: { principalId: uami.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.searchIndexContributor) }
}
resource raSearchSvc 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: search
  name: guid(search.id, uami.id, roles.searchServiceContributor)
  properties: { principalId: uami.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.searchServiceContributor) }
}
resource raKv 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: kv
  name: guid(kv.id, uami.id, roles.kvSecretsUser)
  properties: { principalId: uami.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.kvSecretsUser) }
}
resource raBlob 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: storage
  name: guid(storage.id, uami.id, roles.blobContributor)
  properties: { principalId: uami.properties.principalId, principalType: 'ServicePrincipal', roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.blobContributor) }
}
module acrPull 'acr-pull.bicep' = {
  name: 'acr-pull-${env}'
  scope: resourceGroup(acrResourceGroup)
  params: { acrName: acrName, principalId: uami.properties.principalId, roleId: roles.acrPull }
}

// ---------------------------------------------------------------- Container Apps
resource cae 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-${name}'
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: { destination: 'log-analytics', logAnalyticsConfiguration: { customerId: logs.properties.customerId, sharedKey: logs.listKeys().primarySharedKey } }
    workloadProfiles: [{ name: 'Consumption', workloadProfileType: 'Consumption' }]
    vnetConfiguration: isProd ? { infrastructureSubnetId: '${vnet.id}/subnets/snet-apps', internal: false } : null
    zoneRedundant: isProd
  }
}

var sqlConnection = 'Server=tcp:${sql.properties.fullyQualifiedDomainName},1433;Database=${db.name};Authentication=Active Directory Managed Identity;User Id=${uami.properties.clientId};Encrypt=True;'

resource app 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ca-${name}'
  location: location
  tags: tags
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${uami.id}': {} } }
  dependsOn: [acrPull, raKv, raSearchData, raSearchSvc, raBlob]
  properties: {
    environmentId: cae.id
    workloadProfileName: 'Consumption'
    configuration: {
      ingress: { external: true, targetPort: 8080, transport: 'auto', allowInsecure: false }
      registries: [{ server: '${acrName}.azurecr.io', identity: uami.id }]
      secrets: [{ name: 'ai-api-key', keyVaultUrl: aiKeySecret.properties.secretUri, identity: uami.id }]
    }
    template: {
      containers: [{
        name: 'avantra-agent'
        image: image
        resources: { cpu: json(cfg.cpu), memory: cfg.mem }
        env: [
          { name: 'ASPNETCORE_ENVIRONMENT', value: isProd ? 'Production' : 'Staging' }
          { name: 'AZURE_CLIENT_ID', value: uami.properties.clientId }
          { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appi.properties.ConnectionString }
          { name: 'KeyVault__Uri', value: kv.properties.vaultUri }
          { name: 'Database__Provider', value: 'SqlServer' }
          { name: 'ConnectionStrings__Advisory', value: sqlConnection }
          { name: 'Search__Provider', value: 'AzureAiSearch' }
          { name: 'Search__Endpoint', value: 'https://${search.name}.search.windows.net' }
          { name: 'Search__UseSemanticRanker', value: 'true' }
          { name: 'AI__Endpoint', value: openai.properties.endpoint }
          { name: 'AI__ApiKey', secretRef: 'ai-api-key' }
          { name: 'AI__ChatModel', value: chatModel }
          { name: 'AI__EmbeddingModel', value: embeddingModel }
          { name: 'Ingestion__CrawlOnStartup', value: isProd ? 'true' : 'false' }
        ]
        probes: [
          { type: 'Liveness', httpGet: { path: '/health/live', port: 8080 }, periodSeconds: 30 }
          { type: 'Readiness', httpGet: { path: '/health/ready', port: 8080 }, periodSeconds: 15, failureThreshold: 20 }
        ]
      }]
      scale: { minReplicas: cfg.appMin, maxReplicas: cfg.appMax, rules: [{ name: 'http', http: { metadata: { concurrentRequests: '30' } } }] }
    }
  }
}

output appUrl string = 'https://${app.properties.configuration.ingress.fqdn}'
output searchEndpoint string = 'https://${search.name}.search.windows.net'
output sqlServer string = sql.properties.fullyQualifiedDomainName
output managedIdentityClientId string = uami.properties.clientId
