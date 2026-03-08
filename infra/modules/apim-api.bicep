/*
  APIM — Data Collection API Module
  ===================================
  Configures the "Data Collection API" in Azure API Management with two operations:

    POST /collectlogic  — Routes to the Logic App Standard workflow (collect + validate + transform + store)
    POST /transform     — Routes directly to the Function App transform endpoint (normalize + store)

  The Logic App trigger URL (including SAS signature) is stored as a secret named value in APIM.
  The deploy script updates this named value post-deployment with the real callback URL.
*/

@description('Name of the Azure API Management service to configure.')
param apimName string

@description('Display name / key of the APIM named value that stores the Logic App Standard HTTP trigger callback URL (including SAS token). Updated by the deploy script after deployment.')
param logicAppTriggerNamedValue string

@description('Base URL of the Function App (e.g. https://<funcName>.azurewebsites.net). The /api/transform path is appended by the operation policy.')
param functionAppBaseUrl string

@description('The Function App default host key. Resolved at deploy time via listKeys() and injected directly into the APIM named value.')
@secure()
param functionHostKey string

// Fixed identifier used for both the APIM named value name and the policy {{...}} reference.
var functionAppKeyNamedValueName = 'function-app-host-key'

// ---------------------------------------------------------------------------
// Named value: Logic App trigger URL (secret, updated post-deployment)
// ---------------------------------------------------------------------------

resource logicAppTriggerUrl 'Microsoft.ApiManagement/service/namedValues@2021-08-01' = {
  name: '${apimName}/${logicAppTriggerNamedValue}'
  properties: {
    displayName: logicAppTriggerNamedValue
    // Placeholder replaced by the deploy script after the Logic App is deployed.
    // Must be a syntactically valid absolute URL — APIM validates the send-request policy at deploy time.
    value: 'https://placeholder.invalid/update-after-deploy'
    secret: true
  }
}

// ---------------------------------------------------------------------------
// Named value: Function App host key (secret, set at deploy time via listKeys())
// ---------------------------------------------------------------------------

resource functionAppKey 'Microsoft.ApiManagement/service/namedValues@2021-08-01' = {
  name: '${apimName}/${functionAppKeyNamedValueName}'
  properties: {
    displayName: functionAppKeyNamedValueName
    // Value resolved at deploy time via listKeys() on the Function App host resource — no post-deployment scripting needed.
    value: functionHostKey
    secret: true
  }
}

// ---------------------------------------------------------------------------
// API definition
// ---------------------------------------------------------------------------

resource apimApi 'Microsoft.ApiManagement/service/apis@2021-08-01' = {
  name: '${apimName}/data-collection-api'
  properties: {
    displayName: 'Data Collection API'
    description: 'Receives data payloads and routes them to the Logic App workflow (collect + transform) or directly to the Function App transform endpoint.'
    path: 'datacollection'
    protocols: [ 'https' ]
    apiRevision: '1'
    subscriptionRequired: true
  }
}

// ---------------------------------------------------------------------------
// Operation: POST /collectlogic
// Forwards the request body to the Logic App Standard workflow via a send-request
// policy using the SAS callback URL stored in the named value.
// ---------------------------------------------------------------------------

resource collectLogicOp 'Microsoft.ApiManagement/service/apis/operations@2021-08-01' = {
  parent: apimApi
  name: 'logicapp-collect'
  properties: {
    displayName: 'Collect via Logic App'
    description: 'Sends a data payload to the Logic App Standard workflow, which validates, transforms, and persists the data.'
    method: 'POST'
    urlTemplate: '/collectlogic'
    request: {
      queryParameters: []
      headers: []
      representations: [
        {
          contentType: 'application/json'
          examples: {
            default: {
              value: { source: 'my-system', payload: { key: 'value' } }
            }
          }
        }
      ]
    }
    responses: []
  }
  dependsOn: [logicAppTriggerUrl]
}

resource collectLogicOpPolicy 'Microsoft.ApiManagement/service/apis/operations/policies@2021-08-01' = {
  parent: collectLogicOp
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '''<policies>
  <inbound>
    <base />
    <!-- Forward request to Logic App Standard workflow trigger URL (SAS in named value, updated post-deploy) -->
    <send-request mode="new" response-variable-name="logicAppResponse" timeout="30" ignore-error="false">
      <set-url>{{logicapp-collect-trigger-url}}</set-url>
      <set-method>POST</set-method>
      <set-header name="Content-Type" exists-action="override">
        <value>application/json</value>
      </set-header>
      <set-body>@(context.Request.Body.As<string>(preserveContent: true))</set-body>
    </send-request>
    <return-response response-variable-name="logicAppResponse" />
  </inbound>
  <backend><base /></backend>
  <outbound><base /></outbound>
  <on-error>
    <base />
    <set-status code="502" reason="Logic App call failed" />
  </on-error>
</policies>'''
  }
}

// ---------------------------------------------------------------------------
// Operation: POST /transform
// Forwards the request body directly to the Function App transform endpoint.
// ---------------------------------------------------------------------------

resource transformOp 'Microsoft.ApiManagement/service/apis/operations@2021-08-01' = {
  parent: apimApi
  name: 'function-transform'
  properties: {
    displayName: 'Transform via Function'
    description: 'Sends a data payload directly to the Azure Function transform endpoint for normalization and blob persistence.'
    method: 'POST'
    urlTemplate: '/transform'
    request: {
      queryParameters: []
      headers: []
      representations: [
        {
          contentType: 'application/json'
          examples: {
            default: {
              value: { source: 'my-system', payload: { key: 'value' } }
            }
          }
        }
      ]
    }
    responses: []
  }
}

resource transformOpPolicy 'Microsoft.ApiManagement/service/apis/operations/policies@2021-08-01' = {
  parent: transformOp
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><base /><set-backend-service base-url="${functionAppBaseUrl}" /><rewrite-uri template="/api/transform" /><set-header name="x-functions-key" exists-action="override"><value>{{${functionAppKeyNamedValueName}}}</value></set-header></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /><set-status code="502" reason="Function App call failed" /></on-error></policies>'
  }
}
