@description('Azure region for all resources')
param location string = 'centralus'

@description('Unique suffix for globally unique names')
param suffix string = uniqueString(resourceGroup().id)

// ============================================================
// NETWORKING
// ============================================================

resource vnet 'Microsoft.Network/virtualNetworks@2023-09-01' = {
  name: 'vnet-orders'
  location: location
  properties: {
    addressSpace: { addressPrefixes: ['10.0.0.0/16'] }
    subnets: [
      {
        name: 'snet-aks'
        properties: {
          addressPrefix: '10.0.1.0/24'
        }
      }
      {
        name: 'snet-app'
        properties: {
          addressPrefix: '10.0.2.0/24'
          delegations: [{ name: 'appservice', properties: { serviceName: 'Microsoft.Web/serverFarms' } }]
        }
      }
      {
        name: 'snet-func'
        properties: {
          addressPrefix: '10.0.3.0/24'
          delegations: [{ name: 'funcservice', properties: { serviceName: 'Microsoft.Web/serverFarms' } }]
        }
      }
      {
        name: 'snet-pe'
        properties: {
          addressPrefix: '10.0.4.0/24'
        }
      }
    ]
  }
}

resource nsgAks 'Microsoft.Network/networkSecurityGroups@2023-09-01' = {
  name: 'nsg-aks'
  location: location
  properties: { securityRules: [] }
}

// Intentional gap: overly permissive NSG for demo (agent should flag this)
resource nsgApp 'Microsoft.Network/networkSecurityGroups@2023-09-01' = {
  name: 'nsg-app'
  location: location
  properties: {
    securityRules: [
      {
        name: 'AllowAllHTTPS'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '443'
        }
      }
    ]
  }
}

// ============================================================
// MONITORING
// ============================================================

resource law 'Microsoft.OperationalInsights/workspaces@2022-10-01' = {
  name: 'law-orders-01'
  location: location
  properties: { sku: { name: 'PerGB2018' }, retentionInDays: 30 }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'ai-orders-01'
  location: location
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: law.id
  }
}

// ============================================================
// IDENTITY
// ============================================================

resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-orders-app'
  location: location
}

// ============================================================
// KEY VAULT
// ============================================================

resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: 'kv-orders-${suffix}'
  location: location
  properties: {
    sku: { family: 'A', name: 'standard' }
    tenantId: subscription().tenantId
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
    enablePurgeProtection: false // false for dev — easy cleanup
    networkAcls: { defaultAction: 'Allow' } // Intentional gap: should be Deny with VNet rules
  }
}

// KV role: app identity gets Secrets User
resource kvRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, appIdentity.id, 'Key Vault Secrets User')
  scope: keyVault
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ============================================================
// STORAGE ACCOUNT (order receipts) — intentionally LRS, no geo
// ============================================================

resource storage 'Microsoft.Storage/storageAccounts@2023-01-01' = {
  name: 'storders${suffix}'
  location: location
  sku: { name: 'Standard_LRS' } // Intentional gap: no geo-redundancy
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowSharedKeyAccess: true
    supportsHttpsTrafficOnly: true
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-01-01' = {
  parent: storage
  name: 'default'
}

resource receiptContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-01-01' = {
  parent: blobService
  name: 'order-receipts'
}

// Storage role: app identity gets Blob Data Contributor
resource storageRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, appIdentity.id, 'Storage Blob Data Contributor')
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ============================================================
// POSTGRESQL FLEXIBLE SERVER
// ============================================================

resource postgres 'Microsoft.DBforPostgreSQL/flexibleServers@2023-06-01-preview' = {
  name: 'pg-orders-${suffix}'
  location: location
  sku: { name: 'Standard_B1ms', tier: 'Burstable' }
  properties: {
    version: '16'
    administratorLogin: 'ordersadmin'
    administratorLoginPassword: 'Orders!${suffix}2026'
    storage: { storageSizeGB: 32 }
    backup: { backupRetentionDays: 7, geoRedundantBackup: 'Disabled' }
    highAvailability: { mode: 'Disabled' }
  }
}

resource postgresDb 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2023-06-01-preview' = {
  parent: postgres
  name: 'ordersdb'
}

// Store connection string in Key Vault
resource pgSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'postgres-connection-string'
  properties: {
    value: 'postgresql://ordersadmin:Orders!${suffix}2026@${postgres.properties.fullyQualifiedDomainName}:5432/ordersdb?sslmode=require'
  }
}

// ============================================================
// COSMOS DB (serverless, NoSQL API)
// ============================================================

resource cosmos 'Microsoft.DocumentDB/databaseAccounts@2023-09-15' = {
  name: 'cosmos-orders-${suffix}'
  location: location
  kind: 'GlobalDocumentDB'
  properties: {
    databaseAccountOfferType: 'Standard'
    capabilities: [{ name: 'EnableServerless' }]
    locations: [{ locationName: location, failoverPriority: 0 }]
    consistencyPolicy: { defaultConsistencyLevel: 'Session' }
  }
}

resource cosmosDb 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases@2023-09-15' = {
  parent: cosmos
  name: 'catalog'
  properties: { resource: { id: 'catalog' } }
}

// Intentional gap: partition key /id is bad practice (agent should note this)
resource productsContainer 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers@2023-09-15' = {
  parent: cosmosDb
  name: 'products'
  properties: {
    resource: {
      id: 'products'
      partitionKey: { paths: ['/id'], kind: 'Hash' }
    }
  }
}

resource categoriesContainer 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers@2023-09-15' = {
  parent: cosmosDb
  name: 'categories'
  properties: {
    resource: {
      id: 'categories'
      partitionKey: { paths: ['/categoryId'], kind: 'Hash' }
    }
  }
}

resource cosmosSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'cosmos-connection-string'
  properties: {
    value: cosmos.listConnectionStrings().connectionStrings[0].connectionString
  }
}

// ============================================================
// REDIS CACHE — intentionally Basic (no SLA, no replication)
// ============================================================

resource redis 'Microsoft.Cache/redis@2023-08-01' = {
  name: 'redis-orders-${suffix}'
  location: location
  properties: {
    sku: { name: 'Basic', family: 'C', capacity: 0 } // Intentional gap: Basic = no SLA
    enableNonSslPort: false
    minimumTlsVersion: '1.2'
  }
}

resource redisSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'redis-connection-string'
  properties: {
    value: '${redis.properties.hostName}:6380,password=${redis.listKeys().primaryKey},ssl=True,abortConnect=False'
  }
}

// ============================================================
// SERVICE BUS
// ============================================================

resource serviceBus 'Microsoft.ServiceBus/namespaces@2022-10-01-preview' = {
  name: 'sb-orders-${suffix}'
  location: location
  sku: { name: 'Basic', tier: 'Basic' }
}

resource sbQueue 'Microsoft.ServiceBus/namespaces/queues@2022-10-01-preview' = {
  parent: serviceBus
  name: 'orders-new'
  properties: {
    maxDeliveryCount: 5
    lockDuration: 'PT1M'
    defaultMessageTimeToLive: 'P7D'
  }
}

resource sbSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'sb-connection-string'
  properties: {
    value: listKeys('${serviceBus.id}/AuthorizationRules/RootManageSharedAccessKey', serviceBus.apiVersion).primaryConnectionString
  }
}

// ============================================================
// EVENT HUB
// ============================================================

resource eventHub 'Microsoft.EventHub/namespaces@2023-01-01-preview' = {
  name: 'eh-orders-${suffix}'
  location: location
  sku: { name: 'Basic', tier: 'Basic', capacity: 1 }
}

resource ehHub 'Microsoft.EventHub/namespaces/eventhubs@2023-01-01-preview' = {
  parent: eventHub
  name: 'order-events'
  properties: {
    messageRetentionInDays: 1
    partitionCount: 2
  }
}

resource ehSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'eh-connection-string'
  properties: {
    value: listKeys('${eventHub.id}/AuthorizationRules/RootManageSharedAccessKey', eventHub.apiVersion).primaryConnectionString
  }
}

// ============================================================
// APP SERVICE PLAN + WEB + API
// ============================================================

resource appPlan 'Microsoft.Web/serverfarms@2023-01-01' = {
  name: 'plan-orders'
  location: location
  sku: { name: 'S1', tier: 'Standard' }
  kind: 'linux'
  properties: { reserved: true }
}

resource webApp 'Microsoft.Web/sites@2023-01-01' = {
  name: 'app-orders-web-${suffix}'
  location: location
  kind: 'app,linux'
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${appIdentity.id}': {} } }
  properties: {
    serverFarmId: appPlan.id
    siteConfig: {
      linuxFxVersion: 'PYTHON|3.11'
      alwaysOn: false // Intentional gap: AlwaysOn should be true for production
      appSettings: [
        { name: 'API_URL', value: 'https://app-orders-api-${suffix}.azurewebsites.net' }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsights.properties.ConnectionString }
      ]
    }
    httpsOnly: true
  }
}

resource apiApp 'Microsoft.Web/sites@2023-01-01' = {
  name: 'app-orders-api-${suffix}'
  location: location
  kind: 'app,linux'
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${appIdentity.id}': {} } }
  properties: {
    serverFarmId: appPlan.id
    siteConfig: {
      linuxFxVersion: 'PYTHON|3.11'
      alwaysOn: false // Intentional gap
      appSettings: [
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsights.properties.ConnectionString }
        { name: 'KEY_VAULT_NAME', value: keyVault.name }
        { name: 'AZURE_CLIENT_ID', value: appIdentity.properties.clientId }
        { name: 'AKS_PRICING_URL', value: 'http://pricing-svc.default.svc.cluster.local' }
        { name: 'AKS_INVENTORY_URL', value: 'http://inventory-svc.default.svc.cluster.local' }
        { name: 'AKS_RECOMMENDATION_URL', value: 'http://recommendation-svc.default.svc.cluster.local' }
      ]
    }
    httpsOnly: true
  }
}

// VNet integration for API app
resource apiVnetIntegration 'Microsoft.Web/sites/networkConfig@2023-01-01' = {
  parent: apiApp
  name: 'virtualNetwork'
  properties: { subnetResourceId: vnet.properties.subnets[1].id }
}

// ============================================================
// FUNCTION APP (order processor)
// ============================================================

resource funcPlan 'Microsoft.Web/serverfarms@2023-01-01' = {
  name: 'plan-orders-func'
  location: location
  sku: { name: 'Y1', tier: 'Dynamic' }
  kind: 'functionapp'
  properties: { reserved: true }
}

resource funcApp 'Microsoft.Web/sites@2023-01-01' = {
  name: 'func-orders-${suffix}'
  location: location
  kind: 'functionapp,linux'
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${appIdentity.id}': {} } }
  properties: {
    serverFarmId: funcPlan.id
    siteConfig: {
      linuxFxVersion: 'PYTHON|3.11'
      appSettings: [
        { name: 'AzureWebJobsStorage', value: 'DefaultEndpointsProtocol=https;AccountName=${storage.name};AccountKey=${storage.listKeys().keys[0].value}' }
        { name: 'FUNCTIONS_EXTENSION_VERSION', value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME', value: 'python' }
        // Intentional gap: no App Insights connected (agent should flag this)
        { name: 'KEY_VAULT_NAME', value: keyVault.name }
        { name: 'AZURE_CLIENT_ID', value: appIdentity.properties.clientId }
      ]
    }
    httpsOnly: true
  }
}

// ============================================================
// AKS CLUSTER
// ============================================================

resource aks 'Microsoft.ContainerService/managedClusters@2024-01-01' = {
  name: 'aks-orders-01'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    dnsPrefix: 'aks-orders-${suffix}'
    kubernetesVersion: '1.29.0'
    autoUpgradeProfile: { upgradeChannel: 'none' } // Intentional gap: no auto-upgrade
    networkProfile: {
      networkPlugin: 'azure'
      networkPolicy: null // Intentional gap: no network policy
      serviceCidr: '10.1.0.0/16'
      dnsServiceIP: '10.1.0.10'
    }
    addonProfiles: {
      omsagent: {
        enabled: true
        config: { logAnalyticsWorkspaceResourceID: law.id }
      }
    }
    agentPoolProfiles: [
      {
        name: 'system'
        count: 1
        vmSize: 'Standard_D2s_v5'
        osType: 'Linux'
        mode: 'System'
        availabilityZones: ['1', '2']
        enableAutoScaling: false
      }
      {
        name: 'userpool1'
        count: 1
        vmSize: 'Standard_D2s_v5'
        osType: 'Linux'
        mode: 'User'
        availabilityZones: ['1'] // Intentional gap: single zone
        enableAutoScaling: false // Intentional gap: no autoscaler
        maxPods: 30
      }
    ]
  }
}

// ============================================================
// API MANAGEMENT (Consumption)
// ============================================================

resource apim 'Microsoft.ApiManagement/service@2023-05-01-preview' = {
  name: 'apim-orders-${suffix}'
  location: location
  sku: { name: 'Consumption', capacity: 0 }
  properties: {
    publisherEmail: 'admin@contoso.com'
    publisherName: 'Order Processing App'
  }
}

// ============================================================
// OUTPUTS
// ============================================================

output resourceGroup string = resourceGroup().name
output webAppUrl string = 'https://${webApp.properties.defaultHostName}'
output apiAppUrl string = 'https://${apiApp.properties.defaultHostName}'
output aksClusterName string = aks.name
output postgresServer string = postgres.properties.fullyQualifiedDomainName
output cosmosEndpoint string = cosmos.properties.documentEndpoint
output redisHostName string = redis.properties.hostName
output keyVaultName string = keyVault.name
output storageAccountName string = storage.name
output appInsightsConnectionString string = appInsights.properties.ConnectionString
output logAnalyticsWorkspaceId string = law.properties.customerId
output suffix string = suffix
