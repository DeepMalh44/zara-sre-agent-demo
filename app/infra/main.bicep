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
          networkSecurityGroup: { id: nsg.id }
          natGateway: { id: natGateway.id }
          delegations: [{ name: 'appservice', properties: { serviceName: 'Microsoft.Web/serverFarms' } }]
          serviceEndpoints: [
            { service: 'Microsoft.Storage' }
            { service: 'Microsoft.KeyVault' }
            // Microsoft.ServiceBus removed — SB Standard only supports IP firewall, not VNet rules.
            // SB traffic routes through NAT Gateway; IP allow rule handles access.
            { service: 'Microsoft.EventHub' }
            { service: 'Microsoft.AzureCosmosDB' }
          ]
        }
      }
      {
        name: 'snet-func'
        properties: {
          addressPrefix: '10.0.3.0/24'
          networkSecurityGroup: { id: nsg.id }
          natGateway: { id: natGateway.id }
          delegations: [{ name: 'funcservice', properties: { serviceName: 'Microsoft.Web/serverFarms' } }]
          serviceEndpoints: [
            { service: 'Microsoft.Storage' }
            { service: 'Microsoft.KeyVault' }
            // Microsoft.ServiceBus removed — same reason as snet-app
            { service: 'Microsoft.EventHub' }
            { service: 'Microsoft.AzureCosmosDB' }
          ]
        }
      }
      {
        name: 'snet-pe'
        properties: {
          addressPrefix: '10.0.4.0/24'
          networkSecurityGroup: { id: nsg.id }
        }
      }
    ]
  }
}

// NAT Gateway for VNet outbound internet access
resource natGatewayPip 'Microsoft.Network/publicIPAddresses@2023-09-01' = {
  name: 'pip-nat-orders'
  location: location
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
  zones: ['1', '2', '3']
}

resource natGateway 'Microsoft.Network/natGateways@2023-09-01' = {
  name: 'nat-orders'
  location: location
  sku: { name: 'Standard' }
  properties: {
    idleTimeoutInMinutes: 4
    publicIpAddresses: [{ id: natGatewayPip.id }]
  }
}

resource nsg 'Microsoft.Network/networkSecurityGroups@2023-09-01' = {
  name: 'nsg-orders'
  location: location
  properties: {
    securityRules: [
      {
        name: 'AllowHTTPS'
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
// AZURE MONITOR PRIVATE LINK SCOPE (AMPLS)
// ============================================================

resource ampls 'microsoft.insights/privateLinkScopes@2021-07-01-preview' = {
  name: 'ampls-orders'
  location: 'global'
  properties: {
    accessModeSettings: {
      queryAccessMode: 'Open'
      ingestionAccessMode: 'Open'
    }
  }
}

resource amplsScopedAi 'Microsoft.Insights/privateLinkScopes/scopedResources@2021-07-01-preview' = {
  parent: ampls
  name: 'ai-orders-01'
  properties: { linkedResourceId: appInsights.id }
}

resource amplsScopedLaw 'Microsoft.Insights/privateLinkScopes/scopedResources@2021-07-01-preview' = {
  parent: ampls
  name: 'law-orders-01'
  properties: { linkedResourceId: law.id }
}

// AMPLS Private Endpoint in snet-pe
resource amplsPe 'Microsoft.Network/privateEndpoints@2023-09-01' = {
  name: 'pe-ampls-orders'
  location: location
  properties: {
    subnet: { id: vnet.properties.subnets[3].id } // snet-pe
    privateLinkServiceConnections: [
      {
        name: 'ampls-connection'
        properties: {
          privateLinkServiceId: ampls.id
          groupIds: ['azuremonitor']
        }
      }
    ]
  }
}

// AMPLS Private DNS Zones + VNet links
var amplsDnsZones = [
  'privatelink.monitor.azure.com'
  'privatelink.oms.opinsights.azure.com'
  'privatelink.ods.opinsights.azure.com'
  'privatelink.agentsvc.azure-automation.net'
  'privatelink.blob.core.windows.net'
]

resource amplsDns 'Microsoft.Network/privateDnsZones@2020-06-01' = [for zone in amplsDnsZones: {
  name: zone
  location: 'global'
}]

resource amplsDnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2020-06-01' = [for (zone, i) in amplsDnsZones: {
  parent: amplsDns[i]
  name: 'link-vnet-orders'
  location: 'global'
  properties: {
    virtualNetwork: { id: vnet.id }
    registrationEnabled: false
  }
}]

resource amplsDnsGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2023-09-01' = {
  parent: amplsPe
  name: 'ampls-dns-group'
  properties: {
    privateDnsZoneConfigs: [for (zone, i) in amplsDnsZones: {
      name: replace(zone, '.', '-')
      properties: { privateDnsZoneId: amplsDns[i].id }
    }]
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
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      virtualNetworkRules: [
        { id: vnet.properties.subnets[1].id } // snet-app
        { id: vnet.properties.subnets[2].id } // snet-func
      ]
    }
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
    allowSharedKeyAccess: false // MCAP policy: no key-based auth
    supportsHttpsTrafficOnly: true
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      virtualNetworkRules: [
        { id: vnet.properties.subnets[1].id, action: 'Allow' } // snet-app
        { id: vnet.properties.subnets[2].id, action: 'Allow' } // snet-func
      ]
    }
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

// Storage roles: app identity gets Blob Data Owner + Queue/Table Contributor (MCAP: no key access)
resource storageRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, appIdentity.id, 'Storage Blob Data Owner')
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource storageQueueRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, appIdentity.id, 'Storage Queue Data Contributor')
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '974c5e8b-45b9-4653-ba55-5f855dd0fb88')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource storageTableRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, appIdentity.id, 'Storage Table Data Contributor')
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource storageAcctRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storage.id, appIdentity.id, 'Storage Account Contributor')
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '17d1049b-9a84-46fb-8f53-869881c3d3ab')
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
    network: {
      publicNetworkAccess: 'Enabled' // Required for VNet rules; use 'Disabled' with private endpoint
      delegatedSubnetResourceId: null
    }
  }
}

// PostgreSQL firewall: allow only NAT Gateway IP
resource pgFirewallNat 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2023-06-01-preview' = {
  parent: postgres
  name: 'AllowNatGateway'
  properties: {
    startIpAddress: natGatewayPip.properties.ipAddress
    endIpAddress: natGatewayPip.properties.ipAddress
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
    publicNetworkAccess: 'Enabled' // Will be locked down to VNet via isVirtualNetworkFilterEnabled
    isVirtualNetworkFilterEnabled: true
    virtualNetworkRules: [
      { id: vnet.properties.subnets[1].id, ignoreMissingVNetServiceEndpoint: false }
      { id: vnet.properties.subnets[2].id, ignoreMissingVNetServiceEndpoint: false }
    ]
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
    publicNetworkAccess: 'Enabled'
  }
}

// Redis firewall: allow only NAT Gateway IP
resource redisFirewall 'Microsoft.Cache/redis/firewallRules@2023-08-01' = {
  parent: redis
  name: 'AllowNatGateway'
  properties: {
    startIP: natGatewayPip.properties.ipAddress
    endIP: natGatewayPip.properties.ipAddress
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
  sku: { name: 'Standard', tier: 'Standard' }
  properties: {
    disableLocalAuth: true // MCAP policy: identity-based auth only
    publicNetworkAccess: 'Enabled'
  }
}

// SB IP firewall: allow only NAT Gateway IP (Standard tier supports IP rules)
resource sbNetworkRuleSet 'Microsoft.ServiceBus/namespaces/networkRuleSets@2022-10-01-preview' = {
  parent: serviceBus
  name: 'default'
  properties: {
    defaultAction: 'Deny'
    trustedServiceAccessEnabled: true
    publicNetworkAccess: 'Enabled'
    ipRules: [
      { ipMask: natGatewayPip.properties.ipAddress, action: 'Allow' }
    ]
  }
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

// MCAP: SB connection string secret removed — disableLocalAuth blocks listKeys.
// App uses identity-based auth via SB_CONNECTION_STRING__fullyQualifiedNamespace.

// SB role: MI gets Data Sender + Data Receiver
resource sbSenderRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(serviceBus.id, appIdentity.id, 'Azure Service Bus Data Sender')
  scope: serviceBus
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '69a216fc-b8fb-44d8-bc22-1f3c2cd27a39')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource sbReceiverRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(serviceBus.id, appIdentity.id, 'Azure Service Bus Data Receiver')
  scope: serviceBus
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4f6d3b9b-027b-4f4c-9142-0e5a2a2247e0')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ============================================================
// EVENT HUB
// ============================================================

resource eventHub 'Microsoft.EventHub/namespaces@2023-01-01-preview' = {
  name: 'eh-orders-${suffix}'
  location: location
  sku: { name: 'Standard', tier: 'Standard', capacity: 1 }
  properties: {
    disableLocalAuth: true // MCAP policy: identity-based auth only
    publicNetworkAccess: 'Enabled'
  }
}

// EH VNet rules (Standard tier supports network rules)
resource ehNetworkRuleSet 'Microsoft.EventHub/namespaces/networkRuleSets@2023-01-01-preview' = {
  parent: eventHub
  name: 'default'
  properties: {
    defaultAction: 'Deny'
    trustedServiceAccessEnabled: true
    publicNetworkAccess: 'Enabled'
    virtualNetworkRules: [
      { subnet: { id: vnet.properties.subnets[1].id }, ignoreMissingVnetServiceEndpoint: false }
      { subnet: { id: vnet.properties.subnets[2].id }, ignoreMissingVnetServiceEndpoint: false }
    ]
  }
}

resource ehHub 'Microsoft.EventHub/namespaces/eventhubs@2023-01-01-preview' = {
  parent: eventHub
  name: 'order-events'
  properties: {
    messageRetentionInDays: 1
    partitionCount: 2
  }
}

// MCAP: EH connection string secret removed — disableLocalAuth blocks listKeys.
// App uses identity-based auth via DefaultAzureCredential.

// EH role: MI gets Data Sender
resource ehSenderRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(eventHub.id, appIdentity.id, 'Azure Event Hubs Data Sender')
  scope: eventHub
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '2b629674-e913-4c01-ae53-ef4638d8f975')
    principalId: appIdentity.properties.principalId
    principalType: 'ServicePrincipal'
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
      alwaysOn: true
      appSettings: [
        { name: 'API_URL', value: 'https://app-orders-api-${suffix}.azurewebsites.net' }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: appInsights.properties.ConnectionString }
      ]
    }
    httpsOnly: true
    virtualNetworkSubnetId: vnet.properties.subnets[1].id // snet-app
    vnetRouteAllEnabled: true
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
      alwaysOn: true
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
    virtualNetworkSubnetId: vnet.properties.subnets[1].id // snet-app
    vnetRouteAllEnabled: true
  }
}

// ============================================================
// FUNCTION APP (order processor)
// ============================================================

resource funcPlan 'Microsoft.Web/serverfarms@2023-01-01' = {
  name: 'plan-orders-func'
  location: location
  sku: { name: 'S1', tier: 'Standard' }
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
      alwaysOn: true
      appSettings: [
        // MCAP: identity-based storage (no key access)
        { name: 'AzureWebJobsStorage__accountName', value: storage.name }
        { name: 'AzureWebJobsStorage__credential', value: 'managedidentity' }
        { name: 'AzureWebJobsStorage__clientId', value: appIdentity.properties.clientId }
        { name: 'FUNCTIONS_EXTENSION_VERSION', value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME', value: 'python' }
        // Intentional gap: no App Insights connected (agent should flag this)
        { name: 'KEY_VAULT_NAME', value: keyVault.name }
        { name: 'AZURE_CLIENT_ID', value: appIdentity.properties.clientId }
      ]
    }
    httpsOnly: true
    virtualNetworkSubnetId: vnet.properties.subnets[2].id // snet-func
    vnetRouteAllEnabled: true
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
    kubernetesVersion: '1.34.6'
    autoUpgradeProfile: { upgradeChannel: 'none' } // Intentional gap: no auto-upgrade
    apiServerAccessProfile: {
      authorizedIPRanges: [
        '99.45.2.46/32'       // Admin workstation
        natGatewayPip.properties.ipAddress // NAT Gateway for VNet apps
      ]
    }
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
        vnetSubnetID: vnet.properties.subnets[0].id // snet-aks — CRITICAL: without this, AKS creates its own VNet and PEs/DNS won't work
        availabilityZones: ['1', '2']
        enableAutoScaling: false
      }
      {
        name: 'userpool1'
        count: 1
        vmSize: 'Standard_D2s_v5'
        osType: 'Linux'
        mode: 'User'
        vnetSubnetID: vnet.properties.subnets[0].id // snet-aks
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
