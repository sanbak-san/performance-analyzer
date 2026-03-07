/*
  Role Assignments Module
  =======================
  Grants all managed identity access for this project in one place.

  Assignments:
    - Function App → Log Analytics: Reader          (query telemetry for AI analysis)
    - Function App → Storage:       Blob Data Contributor (write transformed data to blob)
    - Logic App    → Storage:       Blob Data Contributor (Logic App Standard runtime state)
*/

@description('Name of the Log Analytics workspace to grant read access on.')
param logAnalyticsName string

@description('Name of the Storage Account to grant blob access on.')
param storageAccountName string

@description('Principal ID (object ID) of the Function App managed identity.')
param functionAppPrincipalId string

@description('Resource ID of the Function App. Used to create a deterministic role assignment name.')
param functionAppResourceId string

@description('Principal ID (object ID) of the Logic App managed identity.')
param logicAppPrincipalId string

@description('Resource ID of the Logic App. Used to create a deterministic role assignment name.')
param logicAppResourceId string

// ---------------------------------------------------------------------------
// Existing resource references
// ---------------------------------------------------------------------------

resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2021-06-01' existing = {
  name: logAnalyticsName
}

resource storageAccount 'Microsoft.Storage/storageAccounts@2022-09-01' existing = {
  name: storageAccountName
}

// ---------------------------------------------------------------------------
// Function App: Log Analytics Reader
// Allows the analyzer function to query trace data via the Logs Query API.
// ---------------------------------------------------------------------------

resource funcLogAnalyticsReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionAppResourceId, logAnalytics.id, 'log-analytics-reader')
  scope: logAnalytics
  properties: {
    // Log Analytics Reader
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '73c42c96-874c-492b-b04d-ab87d138a893')
    principalId: functionAppPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// ---------------------------------------------------------------------------
// Function App: Storage Blob Data Contributor
// Allows the transform function to write collected data to the blob container.
// ---------------------------------------------------------------------------

resource funcStorageBlobContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(functionAppResourceId, storageAccount.id, 'storage-blob-data-contributor')
  scope: storageAccount
  properties: {
    // Storage Blob Data Contributor
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
    principalId: functionAppPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// ---------------------------------------------------------------------------
// Logic App: Storage Blob Data Contributor
// Required by the Logic App Standard runtime to manage its own state in storage.
// ---------------------------------------------------------------------------

resource logicAppStorageBlobContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(logicAppResourceId, storageAccount.id, 'storage-blob-data-contributor')
  scope: storageAccount
  properties: {
    // Storage Blob Data Contributor
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
    principalId: logicAppPrincipalId
    principalType: 'ServicePrincipal'
  }
}
