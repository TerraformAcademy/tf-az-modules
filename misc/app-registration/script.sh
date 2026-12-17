#!/usr/bin/env bash
set -euo pipefail

Env=$1
apiScopeValue=$2
apiAppRoleValue=$3
adfUserManagedIdentityObjectId=$4
ResourceGroupName=$5
camt54AppServiceName=$6
camt54AppServiceUAMI=$7
SubscriptionId=$8

appIdUri="api://abnamro.onmicrosoft.com/batr-$(echo "$Env" | tr '[:upper:]' '[:lower:]')lz-camt54-as"

appName="batr-adf-camt54-api-auth-$(echo "$Env" | tr '[:upper:]' '[:lower:]')"

### 1. Create App Registration in AAD ###

echo "Checking if App Registration exists..."

appId=$(
  az ad app list \
    --display-name "$appName" \
    --query "[?displayName=='$appName'].appId | [0]" \
    -o tsv
)

if [[ -n "$appId" ]]; then
  echo "App Registration already exists."
  echo "Application ID: $appId"

  objectId=$(
    az ad app show \
      --id "$appId" \
      --query id \
      -o tsv
  )
else
  echo "Creating new App Registration..."

  app=$(
    az ad app create \
      --display-name "$appName" \
      --sign-in-audience "AzureADMyOrg" \
      --identifier-uris "$appIdUri" \
      --enable-id-token-issuance true
  )

  appId=$(echo "$app" | jq -r '.appId')
  objectId=$(echo "$app" | jq -r '.id')

  echo "AppId: $appId"
  echo "ObjectId: $objectId"
fi

### 2. Create Service Principal for the app ###

echo "Checking Azure tenant..."

az account set --subscription "$SubscriptionId"

az account show \
  --query "{TenantId:tenantId,SubscriptionId:id}" \
  -o json

echo "Checking API Service Principal..."

if az ad sp show --id "$appId" > /dev/null 2>&1; then
  echo "API Service Principal already exists."
else
  echo "Creating API Service Principal..."
  az ad sp create --id "$appId"
fi

apiSpId=$(
  az ad sp show \
    --id "$appId" \
    --query id \
    -o tsv
)

echo "API Service Principal Object ID: $apiSpId"

### 3. Expose API scope + add appRole ###

application=$(
  az rest --method GET \
    --uri "https://graph.microsoft.com/v1.0/applications/$objectId?%24select=api,appRoles"
)

scopeId=$(echo "$application" | jq -r --arg value "$apiScopeValue" '[.api.oauth2PermissionScopes[]? | select(.value == $value) | .id][0] // empty')
roleId=$(echo "$application" | jq -r --arg value "$apiAppRoleValue" '[.appRoles[]? | select(.value == $value) | .id][0] // empty')

existingScopes=$(echo "$application" | jq -c '.api.oauth2PermissionScopes // []')
existingRoles=$(echo "$application" | jq -c '.appRoles // []')

if [[ -z "$scopeId" ]]; then
  scopeId=$(uuidgen)
  newScope=$(jq -cn \
    --arg id "$scopeId" \
    --arg value "$apiScopeValue" \
    '{
      id: $id,
      value: $value,
      type: "User",
      isEnabled: true,
      adminConsentDisplayName: "Access API",
      adminConsentDescription: "Allow ADF to access API",
      userConsentDisplayName: "Access API",
      userConsentDescription: "Allow ADF to access API"
    }')
  existingScopes=$(jq -cn --argjson existing "$existingScopes" --argjson addition "$newScope" '$existing + [$addition]')
fi

if [[ -z "$roleId" ]]; then
  roleId=$(uuidgen)
  newRole=$(jq -cn \
    --arg id "$roleId" \
    --arg value "$apiAppRoleValue" \
    '{
      id: $id,
      value: $value,
      allowedMemberTypes: ["Application"],
      displayName: "ADF Caller",
      description: "Allows ADF to call API",
      isEnabled: true
    }')
  existingRoles=$(jq -cn --argjson existing "$existingRoles" --argjson addition "$newRole" '$existing + [$addition]')
fi

if [[ -n "${newScope:-}" || -n "${newRole:-}" ]]; then
  patchBody=$(echo "$application" | jq -c \
    --argjson scopes "$existingScopes" \
    --argjson roles "$existingRoles" \
    '.api = ((.api // {}) + {oauth2PermissionScopes: $scopes}) | .appRoles = $roles | {api: .api, appRoles: .appRoles}')

  az rest --method PATCH \
    --uri "https://graph.microsoft.com/v1.0/applications/$objectId" \
    --headers "Content-Type=application/json" \
    --body "$patchBody"
fi

echo "scopeId: $scopeId"
echo "roleId: $roleId"

### 4. Assign API App Role to ADF User Managed Identity ###

if ! principalIdOfUMI=$(
  az ad sp show \
    --id "$adfUserManagedIdentityObjectId" \
    --query id \
    -o tsv
); then
  principalIdOfUMI=""
fi

if [[ -z "$principalIdOfUMI" ]]; then
  echo "ERROR: The ADF User Managed Identity with ID '$adfUserManagedIdentityObjectId' was not found as a service principal."
  exit 1
fi

apiSp=$(
  az ad sp show \
    --id "$appId" \
    -o json
)
apiSpId=$(echo "$apiSp" | jq -r '.id')

roleId=$(
  az rest --method GET \
    --uri "https://graph.microsoft.com/v1.0/applications/$objectId" \
    --query "appRoles[?value=='$apiAppRoleValue'].id | [0]" \
    -o tsv
)

if [[ -z "$roleId" ]]; then
  echo "ERROR: App role '$apiAppRoleValue' was not found on application '$appId'."
  exit 1
fi

az rest --method POST \
  --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$principalIdOfUMI/appRoleAssignments" \
  --body "{
    \"principalId\": \"$principalIdOfUMI\",
    \"resourceId\": \"$apiSpId\",
    \"appRoleId\": \"$roleId\"
  }"

### 5. Configure App Service AAD Authentication ###

echo "Configure App Service auth to use AAD provider."

az webapp auth update \
  --name "$camt54AppServiceName" \
  --resource-group "$ResourceGroupName" \
  --enabled true \
  --action LoginWithAzureActiveDirectory \
  --aad-allowed-token-audiences "$appIdUri" \
  --aad-client-id "$appId"
